## Builds the mobile `logos-core-nim.app-config.v1` CBOR for in-process
## `logos.remote.tls-tcp` operation (G125 (b), A-C2, G408, G574).
##
## Separated from `gen_remote_pair.nim` to keep `logos_core/runtime/host_config_types`
## clean of `logos_daemon/daemon_config_types` symbol overlap.

import std/[algorithm, os]
import results
import logos_sdk_common/cbor
import logos_core/runtime/host_config_types

export results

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

proc buildMobileRemoteAppConfig*(
    mobileId: string,
    desktopId: string,
    mobileBase: string,
    snapshotFile: string,
    keyFile: string,
    certFile: string,
    clientModule = "remote_client_module",
    clientInstance = "client",
): Result[seq[byte], string] =
  ## Builds a `logos-core-nim.app-config.v1` with `remote.in_process`,
  ## `capability-authority` authorizing `connect_remote` to `desktopId`,
  ## `runtime.store_dir`, and canonical lowercase UUIDv4 `runtime_instance_id`.
  var clientScopes: seq[LcnApScope] = @[
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_module_execution,
      arm_lcn_Ap_module_execution: LcnApModuleExecution(
        targets: LcnApSelector(),
        actions: @[
          LcnApModuleExecutionActionsLIChoice(
            kind: LcnApModuleExecutionActionsLIChoiceKind.Stop
          ),
          LcnApModuleExecutionActionsLIChoice(
            kind: LcnApModuleExecutionActionsLIChoiceKind.Start
          ),
        ],
      ),
    ),
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_runtime_control,
      arm_lcn_Ap_runtime_control: LcnApRuntimeControl(),
    ),
    # [G574] Unconstrained remote runtime-control scope naming the enrolled desktop Runtime.
    LcnApScope(
      kind: LcnApScopeKind.lcn_Ap_runtime_control,
      arm_lcn_Ap_runtime_control: LcnApRuntimeControl(runtimes: Opt.some(@[desktopId])),
    ),
  ]
  sortSet(clientScopes)

  var rules = @[
    LcnApRule(
      kind: LcnApRuleKind.lcn_Ap_allow,
      arm_lcn_Ap_allow: LcnApAllow(
        subject: LcnApSubject(modules: Opt.some(@["logos_capability_authority"])),
        scopes: @[
          LcnApScope(
            kind: LcnApScopeKind.lcn_Ap_provider_access,
            arm_lcn_Ap_provider_access: LcnApProviderAccess(
              contract: LcnApProviderAccessContractChoice(
                kind: LcnApProviderAccessContractChoiceKind.Capability_authority
              ),
              actions: @[LcnApAction(kind: LcnApActionKind.Publish_event)],
              access: Opt.some(
                LcnApAccess(
                  publish_events: Opt.some(
                    @[LcnApDecl(kind: LcnApDeclKind.Tstr, arm_Tstr: "observed_change")]
                  )
                )
              ),
            ),
          )
        ],
      ),
    ),
    LcnApRule(
      kind: LcnApRuleKind.lcn_Ap_allow,
      arm_lcn_Ap_allow: LcnApAllow(
        subject: LcnApSubject(instances: Opt.some(@[clientInstance])),
        scopes: clientScopes,
      ),
    ),
  ]
  sortSet(rules)

  let policy = LcnAuthorityPolicy(
    source: "mobile-remote-client",
    decision_validity_ms: Opt.some(600_000'u64),
    rules: rules,
  )

  let cfg = LcnAppConfig(
    runtime: LcnAppRuntime(
      work_dir: mobileBase / "work",
      state_root: Opt.some(mobileBase / "state"),
      store_dir: Opt.some(mobileBase / "store"),
      runtime_instance_id: Opt.some(mobileId),
    ),
    policy: LcnAppPolicy(
      kind: LcnAppPolicyKind.Capability_authority,
      arm_Capability_authority: LcnAppPolicyARCapabilityAuthorityMap(
        authority: "ca",
        policy: policy,
        evaluation_deadline_ms: Opt.some(60_000'u32),
      ),
    ),
    orchestration: clientInstance,
    modules: @[
      LcnAppModule(
        instance: clientInstance,
        module: clientModule,
        implementation: LcnAppImplementation(
          kind: LcnAppImplementationKind.Direct_static,
          arm_Direct_static: LcnAppImplementationARDirectStaticMap(binding: clientModule),
        ),
        state_assignment: Opt.some(clientInstance),
      ),
      LcnAppModule(
        instance: "ca",
        module: "logos_capability_authority",
        implementation: LcnAppImplementation(
          kind: LcnAppImplementationKind.Direct_static,
          arm_Direct_static: LcnAppImplementationARDirectStaticMap(
            binding: "logos_capability_authority"
          ),
        ),
        state_assignment: Opt.some("ca"),
      ),
    ],
    remote: Opt.some(
      LcnAppRemote(
        snapshot_file: Opt.some(snapshotFile),
        in_process: Opt.some(
          LcnAppRemoteInProcess(
            key_file: keyFile,
            certificate_file: Opt.some(certFile),
          )
        ),
      )
    ),
  )
  cfg.encode()
