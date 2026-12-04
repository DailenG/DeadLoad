# Third-party notices

DeadLoad itself is licensed under the MIT License ([LICENSE](LICENSE)). The setup EXE
(`DeadLoad-<version>-Setup.exe`) also contains the following third-party software. None of it is
modified. The Chocolatey package and the installed program folder contain no third-party code.

## PSAppDeployToolkit 4.1.8

- Copyright (c) 2025 PSAppDeployToolkit Team.
- License: GNU Lesser General Public License v3.0 (LGPL-3.0). The license text ships unchanged
  inside the setup package as `PSAppDeployToolkit\COPYING.Lesser`, and is published at
  <https://github.com/PSAppDeployToolkit/PSAppDeployToolkit/blob/main/COPYING.Lesser>.
- Source: <https://github.com/PSAppDeployToolkit/PSAppDeployToolkit> (release 4.1.8,
  `PSAppDeployToolkit_ModuleOnly.zip`, sha256
  `80b45fb8e518ee98774e16e44599d470e4069a0695a6a359022f954edaa83360`).
- Use: the setup runs DeadLoad's deployment script with this toolkit for its dialogs, logging and
  install phases. The toolkit is loaded at run time as a separate PowerShell module, included as
  published with its own signatures. To use another build of it, change the toolkit entry in
  `build/setup.lock.psd1` and run `build\Build.ps1`; the deployment script
  (`packaging/setup/Invoke-AppDeployToolkit.ps1`) is part of DeadLoad's MIT-licensed source.

## PS2EXE 1.0.18

- Copyright (c) Markus Scholtes.
- License: Microsoft Public License (MS-PL),
  <https://github.com/MScholtes/PS2EXE/blob/master/LICENSE>.
- Source: <https://github.com/MScholtes/PS2EXE>.
- Use: compiles the setup wrapper script into `DeadLoad-<version>-Setup.exe`; the EXE contains
  PS2EXE's host program. It is not included in any other DeadLoad file.
