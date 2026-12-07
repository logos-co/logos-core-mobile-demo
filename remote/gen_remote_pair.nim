## gen_remote_pair.nim: generates a mutually enrolled desktop + mobile pairing
## bundle for remote operation over `logos.remote.tls-tcp` (logos-core-nim v0.6.0,
## G125 (b), G408, G412, G415, G574).
##
## Modes:
##   1. Generate pairing bundle (and optional ready-to-run logosd session):
##        gen-remote-pair --out DIR --host IP --port PORT --openmetrics-pkg DIR \
##          [--sandbox] [--module-host PATH] [--remote-program PATH] \
##          [--key-holder PATH] [--session-dir SHORT_DIR] [--mobile-base DIR] \
##          [--logosd-exe PATH]
##   2. Patch `remote.exports` in daemon-config.cbor with the Runtime-assigned provider ID:
##        gen-remote-pair --set-export PROVIDER_ID --out DIR --session-dir SHORT_DIR \
##          [--logosd-exe PATH]

import std/[algorithm, json, os, posix, strutils, times]
import results
import logos_sdk_common/base/[hex, wipe]
import logos_sdk_common/cbor
import logos_sdk_common/crypto/blake3
import logos_sdk_common/iface/accept
import logos_core/durable
import logos_core/permissions
import logos_core/remote/carrier_types
import logos_core/runtime/store
import logos_core/transport/tls/[p256, params, x509]
import logos_daemon/[
  compose, config, credential, daemon_config_types, evkey, remote_trust_types,
  remotetrust, session, sessioninit, trustfile,
]
import ./mobile_remote_config

const
  OpenmetricsModule = "openmetrics_module"
  OpenmetricsInstance = "openmetrics"

proc die(msg: string) {.noreturn.} =
  try:
    stderr.writeLine("gen-remote-pair: " & msg)
  except IOError:
    discard
  quit(1)

proc readBytes(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let s = readFile(path)
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc fileHash(path: string): seq[byte] =
  let bytes = readBytes(path)
  @(blake3(bytes))

proc writeFileMode(path: string, data: openArray[byte], mode: Mode) =
  createDir(path.parentDir)
  if fileExists(path) or symlinkExists(path):
    removeFile(path)
  var f: File
  if not open(f, path, fmWrite):
    die("cannot open " & path & " for writing")
  if data.len > 0 and f.writeBytes(data, 0, data.len) != data.len:
    f.close()
    die("short write to " & path)
  f.close()
  if chmod(cstring(path), mode) != 0:
    die("chmod failed on " & path)

proc writeTextMode(path, text: string, mode: Mode) =
  writeFileMode(path, text.toOpenArrayByte(0, text.high), mode)

proc cmpBytes(x, y: seq[byte]): int =
  for i in 0 ..< min(x.len, y.len):
    if x[i] != y[i]:
      return cmp(int(x[i]), int(y[i]))
  cmp(x.len, y.len)

proc sortSet[T](xs: var seq[T]) =
  xs.sort(
    proc(x, y: T): int =
      cmpBytes(encodeCbor(toCbor(x)), encodeCbor(toCbor(y)))
  )

proc rootOf(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let set = acceptContractSet(readFile(path)).valueOr:
    die(path & ": " & error)
  @(set.primary.root)

proc libPath(pkgDir, baseName: string): string =
  pkgDir / "lib" / (DynlibFormat % baseName)

type GeneratedParty = object
  id: string
  pkcs8: seq[byte]
  cert: seq[byte]
  spki: seq[byte]
  anchorId: seq[byte]
  anchorHex: string
  peer: LcnRemotePeer
  peerBytes: seq[byte]

proc generateParty(nowSec: int64): GeneratedParty =
  let id = newRuntimeId().valueOr:
    die("newRuntimeId: " & error)
  let key = newP256Key().valueOr:
    die("newP256Key: " & error)
  defer:
    key.free()
  let cert = selfSignedCertificate(
    key,
    CertificateOptions(
      commonName: "logos runtime " & id,
      notBefore: nowSec - ClockSkewSeconds,
      notAfter: nowSec + int64(DefaultValidityDays) * 86400,
      keyUsage: "critical,digitalSignature",
      extendedKeyUsage: "",
    ),
  ).valueOr:
    die("selfSignedCertificate: " & error)
  let spki = spkiDer(key).valueOr:
    die("spkiDer: " & error)
  let pkcs8 = toPkcs8(key).valueOr:
    die("toPkcs8: " & error)
  let anchorId = anchorIdOf(cert)
  let anchorHex = anchorId.toHex
  let record = activeRecord(id, params.TlsTcpProfile, 1'u64, anchorId, [spki]).valueOr:
    die("activeRecord: " & error)
  let peer = LcnRemotePeer(
    format: PeerFormat,
    anchor: LcnRemoteAnchor(id: anchorId, certificate: cert),
    enrollment: record,
  )
  let peerBytes = peer.encode().valueOr:
    die("encode peer: " & error)
  GeneratedParty(
    id: id,
    pkcs8: pkcs8,
    cert: cert,
    spki: spki,
    anchorId: anchorId,
    anchorHex: anchorHex,
    peer: peer,
    peerBytes: peerBytes,
  )

proc buildRchSnapshot(peer: GeneratedParty, snapshotRev = 1'u64): seq[byte] =
  let msg = LcnRchMessage(
    kind: LcnRchMessageKind.lcn_Rch_snapshot,
    arm_lcn_Rch_snapshot: LcnRchSnapshot(
      revision: snapshotRev,
      anchors: @[LcnRchAnchor(id: peer.anchorHex, certificate: peer.cert)],
      records: @[
        LcnRchRecord(
          runtime_instance_id: peer.id,
          revision: 1'u64,
          status: LcnRchRecordStatusChoice(kind: LcnRchRecordStatusChoiceKind.Active),
          anchor: Opt.some(peer.anchorHex),
          keys: @[peer.spki],
        )
      ],
    ),
  )
  msg.encode().valueOr:
    die("encode lcn.rch_snapshot: " & error)

proc openmetricsConfig(autoStart: bool): seq[byte] =
  encodeCbor(
    cborMap(
      (cbor"listen_host", cbor"127.0.0.1"),
      (cbor"port", cbor(0'u64)),
      (cbor"auto_start", cbor(autoStart)),
      (cbor"scrape_timeout_ms", cbor(5000'u64)),
      (cbor"targets", CborValue(kind: ckArray, items: @[])),
    )
  )

proc buildDesktopRules(mobileId: string, omRoot: seq[byte]): seq[LcnApRule] =
  ## [G415] Least-privilege desktop rules authorizing forwarded consumers of
  ## `mobileId` to observe and route to `openmetrics`, plus local `lcn_call`.
  var rcMethods: seq[LcnApDecl]
  for m in [
    "close_route",
    "describe_provider",
    "establish_route",
    "get_self",
    "list_modules",
    "list_provider_exports",
    "list_remote_listeners",
    "renew_route",
  ]:
    rcMethods.add LcnApDecl(kind: LcnApDeclKind.Tstr, arm_Tstr: m)
  sortSet(rcMethods)

  var callActions = @[
    LcnApAction(kind: LcnApActionKind.Call),
    LcnApAction(kind: LcnApActionKind.Establish_route),
    LcnApAction(kind: LcnApActionKind.Renew_route),
  ]
  sortSet(callActions)

  let omContract = LcnApProviderAccessContractChoice(
    kind: LcnApProviderAccessContractChoiceKind.logos_Schema_commitment,
    arm_logos_Schema_commitment: SchemaCommitment(schema_root: omRoot),
  )

  var mobileScopes = @[
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_runtime_control,
      arm_lcn_Ap_runtime_control: LcnApRuntimeControl(methods: Opt.some(rcMethods)),
    ),
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_provider_access,
      arm_lcn_Ap_provider_access: LcnApProviderAccess(
        contract: omContract,
        actions: @[LcnApAction(kind: LcnApActionKind.Discover)],
      ),
    ),
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_provider_access,
      arm_lcn_Ap_provider_access: LcnApProviderAccess(
        contract: omContract,
        actions: callActions,
        providers: Opt.some(LcnApSelector(instances: Opt.some(@[OpenmetricsInstance]))),
      ),
    ),
  ]
  sortSet(mobileScopes)

  var cliScopes = @[
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_provider_access,
      arm_lcn_Ap_provider_access: LcnApProviderAccess(
        contract: omContract,
        actions: @[LcnApAction(kind: LcnApActionKind.Discover)],
      ),
    ),
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_provider_access,
      arm_lcn_Ap_provider_access: LcnApProviderAccess(
        contract: omContract,
        actions: callActions,
        providers: Opt.some(LcnApSelector(instances: Opt.some(@[OpenmetricsInstance]))),
      ),
    ),
  ]
  sortSet(cliScopes)

  result = @[
    LcnApRule(
      kind: LcnApRuleKind.lcn_Ap_allow,
      arm_lcn_Ap_allow: LcnApAllow(
        subject: LcnApSubject(runtimes: Opt.some(@[mobileId])),
        scopes: mobileScopes,
      ),
    ),
    LcnApRule(
      kind: LcnApRuleKind.lcn_Ap_allow,
      arm_lcn_Ap_allow: LcnApAllow(
        subject: LcnApSubject(instances: Opt.some(@["lcn_call"])),
        scopes: cliScopes,
      ),
    ),
  ]
  sortSet(result)

proc dcTlsAddr(host: string, port: uint16): LcnRcRemoteListenerAddress =
  LcnRcRemoteListenerAddress(
    kind: LcnRcRemoteListenerAddressKind.lcn_Rc_tls_tcp_runtime_address,
    arm_lcn_Rc_tls_tcp_runtime_address:
      LcnRcTlsTcpRuntimeAddress(host: host, port: port),
  )

proc patchExport(outDir, sessionDir, providerId, logosdExe: string) =
  let s = Session(dir: sessionDir)
  let (cur, _) = readDaemonConfig(s).valueOr:
    die("readDaemonConfig: " & error)
  var dc = cur
  if dc.remote.isNone or dc.remote.get.listeners.isNone or dc.remote.get.listeners.get.len == 0:
    die("daemon-config has no remote listeners")
  let listenerAddr = dc.remote.get.listeners.get[0].address
  var rem = dc.remote.get
  rem.exports = Opt.some(
    @[
      LcnRcProviderExportRecord(
        listener: listenerAddr,
        provider: LcnRtModuleProviderAddress(provider: providerId),
        enabled: true,
      )
    ]
  )
  dc.remote = Opt.some(rem)
  let bytes = dc.encode().valueOr:
    die("encode updated daemon-config: " & error)
  let trust = readTrust(s).valueOr:
    die("readTrust: " & error)
  discard prepareDaemon(s, bytes, trust, exe = logosdExe, pmCompanion = true).valueOr:
    die("prepareDaemon (after export patch): " & error)
  writeAtomic(s.dir, DaemonConfigName, bytes).isOkOr:
    die("writeAtomic daemon-config.cbor: " & error)
  let copyPath = outDir / "desktop" / "daemon-config.cbor"
  writeFileMode(copyPath, bytes, Mode(0o600))

  let pairPath = outDir / "pair.json"
  if fileExists(pairPath):
    var j = parseJson(readFile(pairPath))
    j["provider_id"] = %providerId
    writeTextMode(pairPath, j.pretty & "\n", Mode(0o644))
  echo "gen-remote-pair: configured remote.exports for provider=", providerId

proc initDesktopSession(
    sessionDir: string,
    desktop: var GeneratedParty,
    mobile: GeneratedParty,
    dcBytes: seq[byte],
    logosdExe: string,
) =
  let s = Session(dir: sessionDir)
  createLayout(s).isOkOr:
    die("createLayout: " & error)
  discard createEvidenceKey(s.keysDir, desktop.id).valueOr:
    die("createEvidenceKey: " & error)
  let trust = initTrust(s, development = false).valueOr:
    die("initTrust: " & error)
  discard prepareDaemon(s, dcBytes, trust, exe = logosdExe, pmCompanion = true).valueOr:
    die("prepareDaemon: " & error)
  writeAtomic(s.dir, DaemonConfigName, dcBytes).isOkOr:
    die("writeAtomic daemon-config.cbor: " & error)
  var (rs, _) = openStore(s.storeDir).valueOr:
    die("openStore: " & error)
  let wroteStore = rs.write(Snapshot(runtimeInstanceId: desktop.id))
  rs.close()
  wroteStore.isOkOr:
    die("store.write: " & error)

  # Install desktop TLS credential (matching `logosctl remote credential new`).
  ensurePrivateDir(s.remoteDir).isOkOr:
    die("ensurePrivateDir remote: " & error)
  ensurePrivateDir(s.credentialDir).isOkOr:
    die("ensurePrivateDir credential: " & error)
  writeAtomic(s.credentialDir, KeyName, desktop.pkcs8).isOkOr:
    die("writeAtomic key.p8: " & error)
  writeAtomic(s.credentialDir, CertName, desktop.cert).isOkOr:
    die("writeAtomic cert.der: " & error)
  writeAtomic(s.credentialDir, PeerName, desktop.peerBytes).isOkOr:
    die("writeAtomic peer.cbor: " & error)
  discard readCredential(s.credentialDir).valueOr:
    die("readCredential verification failed: " & error)

  # Initialize remote trust + mark and import mobile's peer enrollment.
  let t0 = initRemoteTrust(s).valueOr:
    die("initRemoteTrust: " & error)
  let t1 = t0.file.withPeer(mobile.peer).valueOr:
    die("withPeer(mobile): " & error)
  discard commitRemoteTrust(s, t0, t1).valueOr:
    die("commitRemoteTrust: " & error)

proc main() =
  let a = commandLineParams()
  var
    outDir = ""
    host = "127.0.0.1"
    port = 0'u16
    sandbox = false
    openmetricsPkg = getEnv("OPENMETRICS_PKG", "")
    moduleHost = ""
    remoteProgram = ""
    keyHolder = ""
    sessionDir = ""
    mobileBase = ""
    logosdExe = ""
    setExportProvider = ""

  proc needVal(idx: var int, flag: string): string =
    inc idx
    if idx >= a.len:
      die(flag & " requires a value")
    a[idx]

  var i = 0
  while i < a.len:
    case a[i]
    of "--out": outDir = needVal(i, "--out")
    of "--host": host = needVal(i, "--host")
    of "--port":
      try:
        let p = parseInt(needVal(i, "--port"))
        if p <= 0 or p > 65535:
          die("--port must be 1..65535")
        port = uint16(p)
      except ValueError as e:
        die("bad --port: " & e.msg)
    of "--sandbox": sandbox = true
    of "--openmetrics-pkg": openmetricsPkg = needVal(i, "--openmetrics-pkg")
    of "--module-host": moduleHost = needVal(i, "--module-host")
    of "--remote-program": remoteProgram = needVal(i, "--remote-program")
    of "--key-holder": keyHolder = needVal(i, "--key-holder")
    of "--session-dir": sessionDir = needVal(i, "--session-dir")
    of "--mobile-base": mobileBase = needVal(i, "--mobile-base")
    of "--logosd-exe": logosdExe = needVal(i, "--logosd-exe")
    of "--set-export": setExportProvider = needVal(i, "--set-export")
    else:
      die("unknown option: " & a[i])
    inc i

  if setExportProvider.len > 0:
    if outDir.len == 0 or sessionDir.len == 0:
      die("--set-export requires --out and --session-dir")
    patchExport(outDir.absolutePath, sessionDir.absolutePath, setExportProvider, logosdExe)
    return

  if outDir.len == 0 or port == 0 or openmetricsPkg.len == 0:
    die("required: --out DIR --port PORT --openmetrics-pkg DIR")

  let absOut = outDir.absolutePath
  let absMobileBase =
    if mobileBase.len > 0: mobileBase.absolutePath else: absOut / "mobile" / "runtime"
  createDir(absOut / "desktop")
  createDir(absOut / "mobile")

  let nowSec = getTime().toUnix()
  var desktop = generateParty(nowSec)
  var mobile = generateParty(nowSec)
  defer:
    wipe(desktop.pkcs8)
    wipe(mobile.pkcs8)

  # Write identity & credential files (keys strictly 0600, non-symlink).
  writeTextMode(absOut / "desktop" / "id.txt", desktop.id & "\n", Mode(0o644))
  writeFileMode(absOut / "desktop" / "key.p8", desktop.pkcs8, Mode(0o600))
  writeFileMode(absOut / "desktop" / "cert.der", desktop.cert, Mode(0o644))
  writeFileMode(absOut / "desktop" / "peer.cbor", desktop.peerBytes, Mode(0o644))

  writeTextMode(absOut / "mobile" / "id.txt", mobile.id & "\n", Mode(0o644))
  writeFileMode(absOut / "mobile" / "key.p8", mobile.pkcs8, Mode(0o600))
  writeFileMode(absOut / "mobile" / "cert.der", mobile.cert, Mode(0o644))
  writeFileMode(absOut / "mobile" / "peer.cbor", mobile.peerBytes, Mode(0o644))

  # Write mutual lcn.rch_snapshot files (strictly 0600, non-symlink).
  let desktopTrustPath = absOut / "desktop-trust.cbor"
  let mobileTrustPath = absOut / "mobile-trust.cbor"
  writeFileMode(desktopTrustPath, buildRchSnapshot(mobile), Mode(0o600))
  writeFileMode(mobileTrustPath, buildRchSnapshot(desktop), Mode(0o600))

  # Build desktop logosd config + standalone policy.cbor + keyholder.json.
  let omCddl = openmetricsPkg / "openmetrics_module.cddl"
  let omDecl = openmetricsPkg / "configuration-declaration.cbor"
  let omLib = libPath(openmetricsPkg, "logos_openmetrics_module")
  let omRoot = rootOf(omCddl)
  let omArt = LcnAppArtifact(id: OpenmetricsModule, local_path: omLib, hash: fileHash(omLib))

  let omImpl =
    if sandbox:
      LcnAppImplementation(
        kind: LcnAppImplementationKind.Sandbox_hosted_dynamic,
        arm_Sandbox_hosted_dynamic: LcnAppImplementationARSandboxHostedDynamicMap(
          artifact: omArt
        ),
      )
    else:
      LcnAppImplementation(
        kind: LcnAppImplementationKind.Process_hosted_dynamic,
        arm_Process_hosted_dynamic: LcnAppImplementationARProcessHostedDynamicMap(
          artifact: omArt
        ),
      )

  let omMod = LcnAppModule(
    instance: OpenmetricsInstance,
    module: OpenmetricsModule,
    implementation: omImpl,
    primary_contract: Opt.some(SchemaCommitment(schema_root: omRoot)),
    configuration: Opt.some(readBytes(omDecl)),
    # In sandbox mode, disable the embedded HTTP listener so default-deny `[]`
    # works portably under both macOS Seatbelt and Linux Landlock.
    provisioned_configuration: Opt.some(openmetricsConfig(autoStart = not sandbox)),
    state_assignment: Opt.some(OpenmetricsInstance),
  )

  let rules = buildDesktopRules(mobile.id, omRoot)
  let desktopPolicy = LcnAuthorityPolicy(
    source: "mobile-demo-desktop",
    decision_validity_ms: Opt.some(600_000'u64),
    rules: rules,
  )
  let policyBytes = desktopPolicy.encode().valueOr:
    die("encode desktop policy: " & error)
  writeFileMode(absOut / "desktop" / "policy.cbor", policyBytes, Mode(0o600))

  var dc = defaultDaemonConfig(desktop.id)
  if moduleHost.len > 0:
    dc.runtime.module_host = Opt.some(moduleHost)
  if remoteProgram.len > 0:
    dc.runtime.remote_program = Opt.some(remoteProgram)
  dc.policy = LcnDcPolicy(
    kind: LcnDcPolicyKind.Capability_authority,
    arm_Capability_authority: LcnDcPolicyARCapabilityAuthorityMap(
      source: "mobile-demo-desktop",
      decision_validity_ms: Opt.some(600_000'u64),
      recovery: Opt.some(true),
      rules: rules,
    ),
  )
  dc.modules = Opt.some(@[omMod])
  dc.orchestration = Opt.some(LcnDcOrchestration(start: Opt.some(@[OpenmetricsInstance])))
  if sandbox:
    # [Track B] `placement: "sandbox"` + `logos-core-nim.permission-profile.v2` (default-deny `[]`).
    dc.permissions = Opt.some(
      LcnDcPermissions(
        profile: Opt.some(
          LcnDcPermissionsProfileChoice(kind: LcnDcPermissionsProfileChoiceKind.Case1)
        )
      )
    )
  else:
    dc.permissions = Opt.some(
      LcnDcPermissions(
        initial: Opt.some(
          @[
            LcnAppInitialSettings(
              module: OpenmetricsModule,
              permissions: @[
                LcnAppPermissionSetting(
                  permission: HostAmbient, constraints: HostAmbientConstraints
                )
              ],
            )
          ]
        )
      )
    )

  let listener = LcnRcRemoteListenerRecord(
    address: dcTlsAddr(host, port),
    enabled: true,
    runtime_control_enabled: true,
  )
  var dcRemote = LcnDcRemote(enabled: true, listeners: Opt.some(@[listener]))
  if keyHolder.len > 0:
    dcRemote.signing = Opt.some(LcnDcRemoteSigning(kind: LcnDcRemoteSigningKind.Key_holder))
    dcRemote.key_holder = Opt.some(keyHolder)
  dc.remote = Opt.some(dcRemote)

  let dcBytes = dc.encode().valueOr:
    die("encode daemon-config: " & error)
  writeFileMode(absOut / "desktop" / "daemon-config.cbor", dcBytes, Mode(0o600))

  let keyholderInfo = %*{
    "signing": (if keyHolder.len > 0: "key-holder" else: "logosd"),
    "key_holder": keyHolder,
    "key_file": absOut / "desktop" / "key.p8",
    "certificate_file": absOut / "desktop" / "cert.der",
    "desktop_runtime_id": desktop.id,
  }
  writeTextMode(
    absOut / "desktop" / "keyholder.json", keyholderInfo.pretty & "\n", Mode(0o644)
  )

  # Build mobile logos-core-nim.app-config.v1 with remote.in_process.
  let mobileCfgPath = absOut / "mobile" / "remote-app-config.cbor"
  let mobileCfgBytes = buildMobileRemoteAppConfig(
    mobileId = mobile.id,
    desktopId = desktop.id,
    mobileBase = absMobileBase,
    snapshotFile = mobileTrustPath,
    keyFile = absOut / "mobile" / "key.p8",
    certFile = absOut / "mobile" / "cert.der",
  ).valueOr:
    die("buildMobileRemoteAppConfig: " & error)
  writeFileMode(mobileCfgPath, mobileCfgBytes, Mode(0o600))

  # Optionally initialize a complete ready-to-start logosd session directory.
  var absSession = ""
  if sessionDir.len > 0:
    absSession = sessionDir.absolutePath
    initDesktopSession(absSession, desktop, mobile, dcBytes, logosdExe)

  let summary = %*{
    "host": host,
    "port": int(port),
    "sandbox": sandbox,
    "signing": (if keyHolder.len > 0: "key-holder" else: "logosd"),
    "desktop_id": desktop.id,
    "mobile_id": mobile.id,
    "desktop_anchor_id": desktop.anchorHex,
    "mobile_anchor_id": mobile.anchorHex,
    "desktop_trust": desktopTrustPath,
    "mobile_trust": mobileTrustPath,
    "daemon_config": absOut / "desktop" / "daemon-config.cbor",
    "policy_cbor": absOut / "desktop" / "policy.cbor",
    "keyholder_json": absOut / "desktop" / "keyholder.json",
    "mobile_app_config": mobileCfgPath,
    "mobile_key": absOut / "mobile" / "key.p8",
    "mobile_cert": absOut / "mobile" / "cert.der",
    "session_dir": absSession,
  }
  writeTextMode(absOut / "pair.json", summary.pretty & "\n", Mode(0o644))

  echo "gen-remote-pair: wrote pairing bundle to ", absOut
  echo "  desktop_id = ", desktop.id
  echo "  mobile_id  = ", mobile.id
  echo "  endpoint   = ", host, ":", port, " (sandbox=", sandbox, ")"

main()
