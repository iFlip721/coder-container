@{
    # Every exclusion below is a deliberate decision, not a backlog. The point
    # of linting this repo is that a NEW warning means something, so rules that
    # would always fire are turned off here with the reason written down rather
    # than left to drown the real findings.
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # This module is an interactive CLI. Its console output is coloured,
        # human-facing progress - Write-Host is the correct cmdlet for that, and
        # deliberately NOT part of the pipeline. Data is emitted as
        # [pscustomobject] instead (Get-CoderContainer, status, list,
        # Stop-Coder -PassThru), so the two are already properly separated.
        'PSAvoidUsingWriteHost',

        # Get-CoderSshArgs and Get-CoderExecFlags return argv arrays. The plural
        # is accurate; renaming them to a singular noun would be worse English
        # and worse code. Both are private helpers and neither is exported.
        'PSUseSingularNouns',

        # New-CoderContainer and Start-CoderAuthWatch are private helpers called
        # from Invoke-Coder, which is the supported entry point. The one place
        # -WhatIf genuinely matters, Stop-Coder, does implement ShouldProcess.
        'PSUseShouldProcessForStateChangingFunctions',

        # False positive: the Start-ThreadJob script block in Start-CoderAuthWatch
        # declares its parameters in a param() block and receives them through
        # -ArgumentList. PSScriptAnalyzer does not follow that and reports every
        # one as undeclared; $using: would actually be wrong here.
        'PSUseUsingScopeModifierInNewRunspaces',

        # Resolve-CoderBinary probes candidates by executing them, because the
        # System32 ssh.exe passes Test-Path and then fails under group policy. A
        # failed probe means "try the next candidate" and nothing more, so the
        # empty catch is the intent.
        'PSAvoidUsingEmptyCatchBlock',

        # False positive: a script that uses its parameters inside script
        # blocks passed to a Test-Step helper, and the rule does not follow a
        # scriptblock across a function call.
        'PSReviewUnusedParameter'
    )
}
