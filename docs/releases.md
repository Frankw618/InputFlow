# InputFlow local delivery

This checkout is a private application. It has no GitHub release workflow,
Sparkle feed, notarization pipeline, or automatic publishing command.

Use the build and test commands in [personal-build.md](personal-build.md).
For a local update:

1. Run the isolated XCTest suite and build Release from the recorded source.
2. Verify the bundle identifier, version, signature and resources.
3. Save the current InputFlow rules and preferences before replacing the app.
4. Quit InputFlow normally, install the verified bundle into `/Applications`,
   and confirm the live rule data and permission identity are preserved.
5. Verify any ZIP by extracting it and comparing its contents and permissions.
6. Remove uncompressed build copies after verification, leaving one installed app.

Keep source attribution and the GPL-3.0 license. The repository's public-release
review rules still apply if public distribution is ever explicitly requested.
