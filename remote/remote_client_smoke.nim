## remote_client_smoke.nim: in-process (`-d:lcnDirectStaticOnly`, `InProcessRemote`)
## mobile Runtime smoke client that connects over `logos.remote.tls-tcp` to a live
## desktop `logosd` remote node, discovers and routes to the exported
## `openmetrics_module` provider, invokes `get_info`, verifies the live response,
## and cleanly shuts down & destroys the Runtime (G125 (b), A-C1..A-C7).
##
## Usage:
##   remote-client-smoke --config PATH --desktop-id UUID --host IP --port PORT \
##     --openmetrics-cddl PATH [--expect-running true|false]

import std/[atomics, os, strutils]
import results
import logos_sdk_common/abi/[host, types]
import logos_sdk_common/cbor
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/iface/[accept, outcome, surface]
import logos_core/directstatic
import logos_core/runtime/host as rt_host
import ./gen/openmetrics_module_calls

static:
  doAssert DirectStaticOnly and InProcessRemote,
    "remote_client_smoke must be compiled with -d:lcnDirectStaticOnly (InProcessRemote)"

const
  ClientModule = "remote_client_module"
  CaModule = "logos_capability_authority"
  CaInstance = "ca"

proc die(msg: string) {.noreturn.} =
  stderr.writeLine("remote-client-smoke: ERROR: " & msg)
  quit(1)

# Static client module registered via logos_runtime_register_binding ----------------------

type ClientSlot = object
  rc: ptr LogosRuntimeControlBinding
  inited: Atomic[bool]

var clientSlot: ClientSlot

proc clientName(): cstring {.cdecl, gcsafe, raises: [].} =
  ClientModule

proc clientInit(
    input: ptr LogosModuleInitInput, outCtx: ptr ptr LogosModuleContext
): LogosResult {.cdecl, gcsafe, raises: [].} =
  clientSlot.rc = input.runtimeControl
  clientSlot.inited.store(true)
  outCtx[] = cast[ptr LogosModuleContext](addr clientSlot)
  LogosResult()

proc clientDestroy(ctx: ptr LogosModuleContext) {.cdecl, gcsafe, raises: [].} =
  discard

proc clientStaticSymbols(): seq[(string, pointer)] =
  @[
    ("logos_" & ClientModule & "_MODULE_name", cast[pointer](clientName)),
    ("logos_" & ClientModule & "_MODULE_init", cast[pointer](clientInit)),
    ("logos_" & ClientModule & "_MODULE_destroy", cast[pointer](clientDestroy)),
  ]

# Host Embedding API & RC/Route helpers ---------------------------------------------------

proc ec(r: LogosResult): ErrorCode =
  errorCode(int64(r.code)).get

proc msgOf(r: LogosResult): string =
  if r.message == nil: "" else: $r.message

proc registerBinding(
    rt: ptr LogosRuntimeHandle, id: string, table: openArray[(string, pointer)]
): ErrorCode =
  var names = newSeq[string](table.len)
  for i, entry in table:
    names[i] = entry[0]
  var syms = newSeq[LogosRuntimeNativeSymbol](table.len)
  for i in 0 ..< table.len:
    syms[i] = LogosRuntimeNativeSymbol(
      name: cstring(names[i]),
      address: cast[LogosRuntimeSymbolAddress](table[i][1]),
    )
  var b = LogosRuntimeNativeBinding(
    abiVersion: RuntimeHostAbiVersion,
    structSize: csize_t(sizeof(LogosRuntimeNativeBinding)),
    binding: cstring(id),
    symbols: cast[ptr UncheckedArray[LogosRuntimeNativeSymbol]](addr syms[0]),
    symbolCount: csize_t(syms.len),
  )
  runtimeRegisterBinding(rt, addr b).ec

proc rcCall(
    rc: ptr LogosRuntimeControlBinding, meth: string, params: seq[byte]
): tuple[code: ErrorCode, bytes: seq[byte], msg: string] =
  var outBuf: ptr UncheckedArray[uint8]
  var outLen: csize_t
  let p =
    if params.len == 0: nil
    else: cast[ptr UncheckedArray[uint8]](unsafeAddr params[0])
  let r = rc.vtable.call(
    rc, cstring(meth), p, csize_t(params.len), addr outBuf, addr outLen
  )
  result.code = ErrorCode(r.code)
  result.msg = msgOf(r)
  if result.code == ecOk and outBuf != nil and outLen > 0:
    result.bytes = newSeq[byte](int(outLen))
    copyMem(addr result.bytes[0], outBuf, int(outLen))
    rc.vtable.releaseResponse(rc, outBuf, outLen)

proc callRoute(
    h: ptr LogosRouteHandle, meth: string, params: seq[byte]
): tuple[code: ErrorCode, bytes: seq[byte], msg: string] =
  var outBuf: ptr UncheckedArray[uint8]
  var outLen: csize_t
  let p =
    if params.len == 0: nil
    else: cast[ptr UncheckedArray[uint8]](unsafeAddr params[0])
  let r = h.vtable.call(
    h, cstring(meth), p, csize_t(params.len), addr outBuf, addr outLen
  )
  result.code = ErrorCode(r.code)
  result.msg = msgOf(r)
  if result.code == ecOk and outBuf != nil and outLen > 0:
    result.bytes = newSeq[byte](int(outLen))
    copyMem(addr result.bytes[0], outBuf, int(outLen))
    h.vtable.releaseResponse(h, outBuf, outLen)

proc readBytes(path: string): seq[byte] =
  if not fileExists(path):
    die(path & " does not exist")
  let s = readFile(path)
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc main() =
  let a = commandLineParams()
  var
    configPath = ""
    desktopId = ""
    host = "127.0.0.1"
    port = 0'u16
    omCddlPath = ""
    expectRunning = Opt.none(bool)

  proc needVal(idx: var int, flag: string): string =
    inc idx
    if idx >= a.len:
      die(flag & " requires a value")
    a[idx]

  var i = 0
  while i < a.len:
    case a[i]
    of "--config": configPath = needVal(i, "--config")
    of "--desktop-id": desktopId = needVal(i, "--desktop-id")
    of "--host": host = needVal(i, "--host")
    of "--port":
      try:
        port = uint16(parseInt(needVal(i, "--port")))
      except ValueError as e:
        die("bad --port: " & e.msg)
    of "--openmetrics-cddl": omCddlPath = needVal(i, "--openmetrics-cddl")
    of "--expect-running":
      let v = needVal(i, "--expect-running").toLowerAscii
      case v
      of "true", "1": expectRunning = Opt.some(true)
      of "false", "0": expectRunning = Opt.some(false)
      else: die("--expect-running expects true or false")
    else:
      die("unknown option: " & a[i])
    inc i

  if configPath.len == 0 or desktopId.len == 0 or port == 0 or omCddlPath.len == 0:
    die("required: --config PATH --desktop-id UUID --port PORT --openmetrics-cddl PATH")

  # Prepare contract commitments & schemas.
  let rcDocs = rcDocuments()
  let rcSet = acceptContractSet(
    rcDocs[0], rcDocs[1], rcDocs[2], AcceptOptions(system: true)
  ).valueOr:
    die("accept RC contract set: " & error)
  let rcRoot = rcSet.primary.root

  let omSet = acceptContractSet(readFile(omCddlPath)).valueOr:
    die("accept openmetrics contract set: " & error)
  let omRoot = omSet.primary.root
  let omSchemaVal = schemaResponse(omSet, omRoot).valueOr:
    die("openmetrics schemaResponse: " & error)
  let omSchemaBytes = cbor.encodeCbor(omSchemaVal)

  # 1. Create and start in-process DirectStaticOnly mobile Runtime.
  let cfgBytes = readBytes(configPath)
  var rt: ptr LogosRuntimeHandle
  var cfg = LogosRuntimeConfig(
    abiVersion: RuntimeHostAbiVersion,
    structSize: csize_t(sizeof(LogosRuntimeConfig)),
    configurationFormat: AppConfigFormat,
    configuration: cast[ptr UncheckedArray[uint8]](unsafeAddr cfgBytes[0]),
    configurationLen: csize_t(cfgBytes.len),
  )
  let cr = runtimeCreate(addr cfg, addr rt)
  if cr.ec != ecOk:
    die("logos_runtime_create failed: " & $cr.ec & " " & msgOf(cr))

  var rtDestroyed = false
  defer:
    if not rtDestroyed and rt != nil:
      discard runtimeRequestShutdown(rt)
      discard runtimeWaitForShutdown(rt)
      discard runtimeDestroy(rt)

  let rb = registerBinding(rt, ClientModule, clientStaticSymbols())
  if rb != ecOk:
    die("logos_runtime_register_binding failed: " & $rb)

  let sr = runtimeStart(rt)
  if sr.ec != ecOk:
    die("logos_runtime_start failed: " & $sr.ec & " " & msgOf(sr))
  echo "1. in-process mobile Runtime started (lcnDirectStaticOnly=true, InProcessRemote=true)"

  let rc = clientSlot.rc
  if rc == nil:
    die("client module did not receive Runtime Control binding")

  # Start Capability Authority instance so remote connect_remote authorization runs.
  let caReq = encode(
    LogosNSRuntimeControlStartModuleRequest(
      module: CaModule, instance: Opt.some(CaInstance)
    )
  ).valueOr:
    die("encode start_module(ca): " & error)
  let caRes = rcCall(rc, "start_module", caReq)
  if caRes.code != ecOk:
    die("start_module(ca) failed: " & $caRes.code & " " & caRes.msg)
  echo "2. local Capability Authority bound"

  # 2. Connect to desktop logosd over logos.remote.tls-tcp.
  let epBytes = encode(
    LogosNSRuntimeControlRuntimeEndpoint(
      runtime_instance_id: Opt.some(desktopId),
      address: LogosNSRuntimeControlRuntimeAddress(
        kind: LogosNSRuntimeControlRuntimeAddressKind.logos_NS_runtime_control_Tls_tcp_runtime_address,
        arm_logos_NS_runtime_control_Tls_tcp_runtime_address:
          LogosNSRuntimeControlTlsTcpRuntimeAddress(host: host, port: port),
      ),
    )
  ).valueOr:
    die("encode remote endpoint: " & error)

  var remRc: LogosRuntimeControlBinding
  var rcContractRoot = ContractRoot(rcRoot)
  let connRes = rc.vtable.connectRemote(
    rc,
    cast[ptr UncheckedArray[uint8]](unsafeAddr epBytes[0]),
    csize_t(epBytes.len),
    addr rcContractRoot,
    addr remRc,
  )
  if connRes.ec != ecOk:
    die("connect_remote failed: " & $connRes.ec & " " & msgOf(connRes))
  echo "3. connect_remote to desktop ", desktopId, " (", host, ":", port, ") succeeded over logos.remote.tls-tcp"

  var remReleased = false
  defer:
    if not remReleased:
      remRc.vtable.release(addr remRc)

  # 3. Verify remote list_modules shows the exported openmetrics_module provider.
  let lmReq = encode(LogosNSRuntimeControlListModulesRequest()).valueOr:
    die("encode list_modules: " & error)
  let lmRes = rcCall(addr remRc, "list_modules", lmReq)
  if lmRes.code != ecOk:
    die("remote list_modules failed: " & $lmRes.code & " " & lmRes.msg)
  let lmResp = LogosNSRuntimeControlListModulesResponse.decode(lmRes.bytes).valueOr:
    die("decode remote list_modules: " & error)
  var providerId = ""
  for m in lmResp.modules:
    if m.module == "openmetrics_module" and m.provider.isSome:
      providerId = m.provider.get.provider
      break
  if providerId.len == 0:
    die("remote list_modules did not expose exported openmetrics_module provider")
  echo "4. remote list_modules saw exported provider ", providerId, " (openmetrics_module)"

  # 4. Establish remote route to desktop's exported openmetrics_module.
  let estReq = encode(
    LogosNSRuntimeControlEstablishRouteRequest(
      request_key: "mobile-smoke-openmetrics-1",
      contract: SchemaCommitment(schema_root: @omRoot),
      cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
        kind: LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
      ),
      provider: Opt.some(LogosNSRuntimeModuleProviderAddress(provider: providerId)),
      access: LogosNSRuntimeControlRouteAccess(),
    )
  ).valueOr:
    die("encode establish_route: " & error)
  let estRes = rcCall(addr remRc, "establish_route", estReq)
  if estRes.code != ecOk:
    die("remote establish_route failed: " & $estRes.code & " " & estRes.msg)
  let estResp = LogosNSRuntimeControlEstablishRouteResponse.decode(estRes.bytes).valueOr:
    die("decode establish_route: " & error)
  if estResp.routes.len != 1:
    die("expected 1 route from establish_route, got " & $estResp.routes.len)
  let routeId = estResp.routes[0].route
  echo "5. establish_route succeeded: route=", routeId, " state=", estResp.routes[0].state.kind

  # 5. Materialize route (opens single-use TLS-TCP provider session + socketpair leg).
  var omHandle: LogosRouteHandle
  var omContractRoot = ContractRoot(omRoot)
  let matRes = remRc.vtable.materializeRoute(
    addr remRc,
    cstring(routeId),
    addr omContractRoot,
    cast[ptr UncheckedArray[uint8]](unsafeAddr omSchemaBytes[0]),
    csize_t(omSchemaBytes.len),
    addr omHandle,
  )
  if matRes.ec != ecOk:
    die("materialize_route failed: " & $matRes.ec & " " & msgOf(matRes))
  echo "6. materialize_route succeeded (in-process TLS 1.3 provider session open)"

  # 6. Call openmetrics_module.get_info over the live remote TLS-TCP route!
  let callReq = encode(OpenmetricsGetInfoRequest()).valueOr:
    die("encode OpenmetricsGetInfoRequest: " & error)
  let callRes = callRoute(addr omHandle, "get_info", callReq)
  omHandle.vtable.release(addr omHandle)
  if callRes.code != ecOk:
    die("remote get_info call failed: " & $callRes.code & " " & callRes.msg)
  let info = OpenmetricsGetInfoResponse.decode(callRes.bytes).valueOr:
    die("decode OpenmetricsGetInfoResponse: " & error)

  if info.listen_host != "127.0.0.1":
    die("unexpected listen_host from remote openmetrics_module: " & info.listen_host)
  if expectRunning.isSome and info.running != expectRunning.get:
    die(
      "unexpected running=" & $info.running & " (expected " & $expectRunning.get & ")"
    )
  echo "7. remote openmetrics_module.get_info live response: running=", info.running,
    " listen_host=", info.listen_host, " port=", info.port, " targets=", info.targets.len

  # 7. Release remote RC binding and cleanly shut down & destroy in-process Runtime.
  remRc.vtable.release(addr remRc)
  remReleased = true

  let rr = runtimeRequestShutdown(rt)
  if rr.ec != ecOk:
    die("logos_runtime_request_shutdown failed: " & $rr.ec & " " & msgOf(rr))
  let wr = runtimeWaitForShutdown(rt)
  if wr.ec != ecOk:
    die("logos_runtime_wait_for_shutdown failed: " & $wr.ec & " " & msgOf(wr))
  let dr = runtimeDestroy(rt)
  if dr.ec != ecOk:
    die("logos_runtime_destroy failed: " & $dr.ec & " " & msgOf(dr))
  rtDestroyed = true

  echo "REMOTE_CLIENT_SMOKE_OK"

main()
