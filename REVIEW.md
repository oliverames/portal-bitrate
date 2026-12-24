# Review instructions

Failure in this repo means broken bitrate negotiation or overlay behavior, a privileged relay that accepts connections it should refuse, or broken build, notarization, or release scripts. Those are always Important.

- Every claim about behavior needs a file path and line number as evidence.
- If a bug is part of a pattern, name the pattern so every call site gets fixed.
- The relay runs as a root LaunchDaemon (`Scripts/build.sh:29` installs its plist). Any change to `PortalBitrateRelay/main.swift` must keep the administrator check and code signing requirement in `shouldAcceptNewConnection` (`PortalBitrateRelay/main.swift:298-300`, `Packages/PortalCore/Sources/PortalCore/Identity.swift:14`), and every new `RelayProtocol` method must validate its inputs.
- When the protocol port in `PortalCore` changes, regenerate the golden fixtures with `Scripts/golden/generate_golden.py` rather than editing expected bytes by hand.
- `PortalBitrate.xcodeproj` is generated from `project.yml`, so review `project.yml` and check that the project was regenerated with it.
- Skip build output and anything `swift test --package-path Packages/PortalCore` already checks.
- Style and naming are a Nit. Report five of those at most.
