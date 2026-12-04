# PSAppDeployToolkit configuration overrides for the DeadLoad setup. PSADT 4.1 merges this file over
# the module's own Config\config.psd1, so only DeadLoad's values are here; every other setting
# (logs in %SystemRoot%\Logs\Software, Fluent dialogs, timeouts, exit codes) is the toolkit default.
# Asset paths are relative to this folder; the build stages Assets\AppIcon.png from the brand
# artwork (design/brand/png/deadload-256.png). The classic banner is not overridden: the setup
# uses the Fluent dialogs, which do not show it.
@{
    Assets = @{
        Logo = '..\Assets\AppIcon.png'
        LogoDark = '..\Assets\AppIcon.png'
    }

    Toolkit = @{
        CompanyName = 'DeadLoad'
    }
}
