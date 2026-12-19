# App Group startup fallback

The crash fixed by this checkpoint was a main-thread `EXC_BREAKPOINT` during `MinisApp.init` → `SoulStore.refreshCache` when `containerURL(forSecurityApplicationGroupIdentifier: "group.com.openminis.app")` returned `nil` and the old path force-unwrapped it.

`AIChatViewModel` resolves the App Group once. A valid signed container remains the canonical location. If it is unavailable, app-owned `MinisFileProvider/` and `MinisConfig/` paths resolve under `Library/MinisChat/AppGroupFallback/`; this prevents startup loss while making the limitation explicit. `hasSharedAppGroupContainer` is false in that mode.

The fallback is deliberately not returned by the shared-container API and is not exposed to ShareExtension or FileProvider. The main app skips FileProvider domain registration and the App Group watcher when the entitlement is unavailable. A later correctly signed launch migrates fallback `MinisFileProvider/{memory,skills,shared}` and `MinisConfig` contents into the real group, without overwriting destination files that already exist.

`Minis.entitlements`, `ShareExtension.entitlements`, and `FileProvider.entitlements` still require the same `group.com.openminis.app` value. The fallback is not a replacement for signing or provisioning; it only prevents a malformed/self-signed installation from crashing before the user can inspect or repair it.

Static coverage: `src/ios/MinisTests/Standalone/AppGroupFallbackTests.py`. This does not prove the final signed archive's entitlements or device behavior.
