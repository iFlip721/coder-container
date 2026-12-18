@{
    RootModule        = 'posh-codeWrapper.psm1'
    ModuleVersion     = '0.4.0'
    GUID              = '8f3b2c14-5d6e-4a71-9b02-1c7e5a9d4f20'
    Author            = 'posh-codeWrapper contributors'
    CompanyName       = 'Unknown'
    Copyright         = 'Copyright (c) posh-codeWrapper contributors. All rights reserved.'
    Description       = 'One Power Platform dev container per project folder, reached over SSH, with the Codex agent inside it.'

    PowerShellVersion   = '7.0'
    CompatiblePSEditions = @('Core')

    # NOT RequiredModules = @('ThreadJob'). Start-ThreadJob ships with
    # PowerShell 7 as Microsoft.PowerShell.ThreadJob, under a different name
    # from the old gallery module - requiring 'ThreadJob' would fail to import
    # on a stock PS7. The auth watcher probes for the cmdlet and degrades
    # quietly if it is missing, which is the right behaviour here.

    FormatsToProcess  = @('posh-codeWrapper.format.ps1xml')
    FunctionsToExport = @('Invoke-Coder','Get-CoderKey','Get-CoderContainer','Stop-Coder','Remove-Coder')
    AliasesToExport   = @('coder','killcoder','nukecoder')
    CmdletsToExport   = @()
    VariablesToExport = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('PowerPlatform','Docker','SSH','Dataverse','Codex','AI')
            ProjectUri = 'https://github.com/your-org/posh-codeWrapper'
        }
    }
}
