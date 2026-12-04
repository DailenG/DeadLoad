# Pins for the setup EXE build (build/DeadLoadSetup.psm1). Change a pin only in a reviewed commit,
# from the vendor's published value or a measured hash, and run the sandbox acceptance after it.
@{
    # PSAppDeployToolkit, LGPL-3.0, shipped unmodified (its COPYING.Lesser is in the module
    # folder). Not committed: its language files are not 7-bit ASCII. The build fetches the
    # module-only zip into the build cache and refuses any other sha256 (GitHub's release asset
    # digest for 4.1.8).
    PSAppDeployToolkit = @{
        Version = '4.1.8'
        Url     = 'https://github.com/PSAppDeployToolkit/PSAppDeployToolkit/releases/download/4.1.8/PSAppDeployToolkit_ModuleOnly.zip'
        Sha256  = '80b45fb8e518ee98774e16e44599d470e4069a0695a6a359022f954edaa83360'
    }

    # ps2exe (MS-PL), the compiler of the setup EXE: the module runs at build time only, and the
    # host program it compiles is inside the EXE (THIRD-PARTY-NOTICES.md). The
    # build uses an installed module of exactly this version or saves it from the PowerShell
    # Gallery into the build cache, and refuses script files whose sha256 differs (measured on
    # the Gallery package of 1.0.18, 2026-12-04).
    Ps2exe = @{
        Version = '1.0.18'
        Sha256  = @{
            'ps2exe.ps1'  = '94613e703fa2ec67a01255e5917a056a9406fd31c557685b7ae76417f706a09a'
            'ps2exe.psm1' = 'e27da8205a1281e0089dbb06036eeaa9568d22c4a26edc0cff66234efe9a735b'
        }
    }
}
