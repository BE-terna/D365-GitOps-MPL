<#
This Source Code Form is subject to the terms of the Mozilla Public
License, v. 2.0. If a copy of the MPL was not distributed with this
file, You can obtain one at https://mozilla.org/MPL/2.0/.
#>
#Requires -Version 7.0

BeforeAll {
    $script:repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
    $script:moduleRoot = Join-Path $repositoryRoot 'D365GitOps'
    $script:mergeScript = Join-Path $moduleRoot 'functions/MergeDrivers/Merge-D365LabelFile.ps1'
    $script:registerScript = Join-Path $moduleRoot 'functions/DeveloperSetup/Register-D365LabelFileMergeDriver.ps1'
    $script:dailyBuildScript = Join-Path $moduleRoot 'functions/DailyBuild/Merge-DailyBuildBranch.ps1'

    # Runs the driver the way git does: separate pwsh process, relative temp file names.
    function Invoke-LabelMerge {
        param(
            [string]
            $Base
            ,
            [string]
            $Ours
            ,
            [string]
            $Theirs
        )

        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        [System.IO.File]::WriteAllText((Join-Path $directory 'Base.txt'), $Base)
        [System.IO.File]::WriteAllText((Join-Path $directory 'Ours.txt'), $Ours)
        [System.IO.File]::WriteAllText((Join-Path $directory 'Theirs.txt'), $Theirs)
        Push-Location $directory
        try {
            $null = & pwsh -NoProfile -File $mergeScript -Base Base.txt -Ours Ours.txt -Theirs Theirs.txt -FilePath test.label.txt 2>&1
            $exitCode = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }
        return [pscustomobject]@{
            ExitCode = $exitCode
            Text     = [System.IO.File]::ReadAllText((Join-Path $directory 'Ours.txt'))
        }
    }

    function New-LabelRepository {
        param(
            [string]
            $Path
        )

        $null = New-Item -ItemType Directory -Path $Path -Force
        & git -C $Path init --quiet --initial-branch=main
        & git -C $Path config user.name test
        & git -C $Path config user.email test@example.com
        & git -C $Path config core.autocrlf false
        & git -C $Path config commit.gpgsign false
        [System.IO.File]::WriteAllText((Join-Path $Path '.gitattributes'), "**/AxLabelFile/LabelResources/*/*.label.txt merge=d365fo-label`n")
    }

    function Add-LabelCommit {
        param(
            [string]
            $Path
            ,
            [string]
            $File
            ,
            [string]
            $Text
        )

        $target = Join-Path $Path $File
        $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force
        [System.IO.File]::WriteAllText($target, $Text)
        & git -C $Path add --all
        & git -C $Path commit --quiet -m 'labels'
    }
}

Describe 'Merge-D365LabelFile' {
    It 'keeps labels added on both sides, sorted' {
        $result = Invoke-LabelMerge -Base "A=1`nY=9`n" -Ours "A=1`nE=5`nY=9`n" -Theirs "A=1`nD=a\\b\r\nc`n ;comment`nY=9`n"
        $result.ExitCode | Should -Be 0
        $result.Text | Should -BeExactly "A=1`nD=a\\b\r\nc`n ;comment`nE=5`nY=9`n"
    }

    It 'keeps a change of letter case on <Side>' -ForEach @(
        @{ Side = 'ours'; Ours = "A=invoice`n"; Theirs = "A=Invoice`n" }
        @{ Side = 'theirs'; Ours = "A=Invoice`n"; Theirs = "A=invoice`n" }
    ) {
        $result = Invoke-LabelMerge -Base "A=Invoice`n" -Ours $Ours -Theirs $Theirs
        $result.ExitCode | Should -Be 0
        $result.Text | Should -BeExactly "A=invoice`n"
    }

    It 'keeps a comment changed on <Side>' -ForEach @(
        @{ Side = 'ours'; Ours = "A=1`n ;{Locked}`n"; Theirs = "A=1`n ;old`n" }
        @{ Side = 'theirs'; Ours = "A=1`n ;old`n"; Theirs = "A=1`n ;{Locked}`n" }
    ) {
        $result = Invoke-LabelMerge -Base "A=1`n ;old`n" -Ours $Ours -Theirs $Theirs
        $result.ExitCode | Should -Be 0
        $result.Text | Should -BeExactly "A=1`n ;{Locked}`n"
    }

    It 'combines a value changed on one side with a comment changed on the other' {
        $result = Invoke-LabelMerge -Base "A=1`n" -Ours "A=2`n" -Theirs "A=1`n ;new`n"
        $result.ExitCode | Should -Be 0
        $result.Text | Should -BeExactly "A=2`n ;new`n"
    }

    It 'removes a comment deleted on one side' {
        $result = Invoke-LabelMerge -Base "A=1`n ;old`n" -Ours "A=1`n ;old`n" -Theirs "A=1`n"
        $result.ExitCode | Should -Be 0
        $result.Text | Should -BeExactly "A=1`n"
    }

    It 'reports a conflict for a value changed on both sides, with each comment once' {
        $result = Invoke-LabelMerge -Base "A=1`n ;c`nB=2`n" -Ours "A=ours`n ;c`nB=2`n" -Theirs "A=theirs`n ;c`nB=2`n"
        $result.ExitCode | Should -Be 1
        $result.Text | Should -BeExactly "<<<<<<< ours`nA=ours`n ;c`n=======`nA=theirs`n ;c`n>>>>>>> theirs`nB=2`n"
    }

    It 'reports a conflict for a comment changed on both sides' {
        $result = Invoke-LabelMerge -Base "A=1`n ;c`n" -Ours "A=1`n ;ours`n" -Theirs "A=1`n ;theirs`n"
        $result.ExitCode | Should -Be 1
        $result.Text | Should -BeExactly "<<<<<<< ours`nA=1`n ;ours`n=======`nA=1`n ;theirs`n>>>>>>> theirs`n"
    }

    It 'drops a label deleted on one side and reports a conflict when the other side changed it' {
        (Invoke-LabelMerge -Base "A=1`nB=2`n" -Ours "B=2`n" -Theirs "A=1`nB=2`n").Text | Should -BeExactly "B=2`n"
        $result = Invoke-LabelMerge -Base "A=x`nB=2`n" -Ours "B=2`n" -Theirs "A=X`nB=2`n"
        $result.ExitCode | Should -Be 1
        $result.Text | Should -BeExactly "<<<<<<< ours`n=======`nA=X`n>>>>>>> theirs`nB=2`n"
    }
}

Describe 'Register-D365LabelFileMergeDriver' {
    It 'registers a driver that merges paths with spaces (<Mode>)' -ForEach @(
        @{ Mode = 'script' }
        @{ Mode = 'module' }
    ) {
        $path = Join-Path $TestDrive "repo-$Mode"
        New-LabelRepository -Path $path
        $register = if ($Mode -eq 'module') {
            "Import-Module '$(Join-Path $moduleRoot 'D365GitOps.psd1')'; Register-D365LabelFileMergeDriver"
        }
        else { "& '$registerScript'" }
        $null = & pwsh -NoProfile -WorkingDirectory $path -Command $register 6>&1
        $LASTEXITCODE | Should -Be 0

        $driver = & git -C $path config --local merge.d365fo-label.driver
        $driver | Should -BeLike 'pwsh -NoProfile -File "*/Merge-D365LabelFile.ps1" -Base %O -Ours %A -Theirs %B -MarkerSize %L -FilePath %P'
        $driver | Should -Not -Match '\\'

        $file = 'My Package/My Model/AxLabelFile/LabelResources/en-US/My.en-US.label.txt'
        Add-LabelCommit -Path $path -File $file -Text "A=1`nY=9`n"
        & git -C $path switch --quiet -c theirs
        Add-LabelCommit -Path $path -File $file -Text "A=1`nD=4`nY=9`n"
        & git -C $path switch --quiet main
        Add-LabelCommit -Path $path -File $file -Text "A=1`nE=5`nY=9`n"
        $output = & git -C $path merge theirs -m merge 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $output
        [System.IO.File]::ReadAllText((Join-Path $path $file)) | Should -BeExactly "A=1`nD=4`nE=5`nY=9`n"
    }

    It 'uses -MergeLabelScriptPath also when the module is loaded' {
        $path = Join-Path $TestDrive 'repo-custom'
        New-LabelRepository -Path $path
        $custom = Join-Path $TestDrive 'Custom.ps1'
        Copy-Item $mergeScript $custom
        $null = & pwsh -NoProfile -WorkingDirectory $path -Command "Import-Module '$(Join-Path $moduleRoot 'D365GitOps.psd1')'; Register-D365LabelFileMergeDriver -MergeLabelScriptPath '$custom'" 6>&1
        & git -C $path config --local merge.d365fo-label.driver | Should -BeLike '*/Custom.ps1" -Base*'
    }
}

Describe 'Merge-DailyBuildBranch' {
    It 'merges pull requests that add labels at the same place (<Layout> layout)' -ForEach @(
        @{ Layout = 'module' }
        @{ Layout = 'extension' }
    ) {
        $root = Join-Path $TestDrive "daily-$Layout"
        $scriptPath = $dailyBuildScript
        if ($Layout -eq 'extension') {
            # Same layout as in azure-devops-extension/vss-extension.json
            $task = Join-Path $root 'tasks/Merge-DailyBuildBranch'
            $null = New-Item -ItemType Directory -Path (Join-Path $task 'ps_modules') -Force
            Copy-Item $moduleRoot (Join-Path $task 'ps_modules/D365GitOps') -Recurse
            $scriptPath = Join-Path $task 'Merge-DailyBuildBranch.ps1'
            Copy-Item $dailyBuildScript $scriptPath
        }

        $seed = Join-Path $root 'seed'
        $file = 'P/My Model/AxLabelFile/LabelResources/en-US/My.en-US.label.txt'
        New-LabelRepository -Path $seed
        Add-LabelCommit -Path $seed -File $file -Text "A=1`nY=9`n"
        foreach ($change in @{ Name = 'one'; Text = "A=1`nD=4`nY=9`n" }, @{ Name = 'two'; Text = "A=1`nE=5`nY=9`n" }) {
            & git -C $seed switch --quiet -c $change.Name main
            Add-LabelCommit -Path $seed -File $file -Text $change.Text
        }
        $origin = Join-Path $root 'origin.git'
        $clone = Join-Path $root 'clone'
        & git clone --quiet --bare $seed $origin 2>&1 | Out-Null
        & git clone --quiet --config core.autocrlf=false $origin $clone 2>&1 | Out-Null
        & git -C $clone config user.name test
        & git -C $clone config user.email test@example.com

        # Azure DevOps is replaced with local functions
        $runner = Join-Path $root 'run.ps1'
        [System.IO.File]::WriteAllText($runner, @"
function global:az {
    switch -Wildcard ("`$args") {
        'extension list*' { '["azure-devops"]' }
        'repos pr list*' { '[{"pullRequestId":1,"sourceRefName":"refs/heads/one","labels":null},{"pullRequestId":2,"sourceRefName":"refs/heads/two","labels":null}]' }
        'repos show*' { 'id' }
    }
}
function global:Invoke-RestMethod { }
& '$scriptPath' -OrganizationUri 'https://example.invalid' -Project p -RepositoryName r -RepositoryDirectory '$clone' -Pat x
"@)
        $output = & pwsh -NoProfile -File $runner *>&1 | Out-String

        $output | Should -Match 'Merged:  !1, !2' -Because $output
        $output | Should -Match 'Skipped: \(none\)'
        & git -C $clone config merge.d365fo-label.driver | Should -BeLike 'pwsh -NoProfile -File "*/Merge-D365LabelFile.ps1"*'
        & git -C $clone config merge.d365fo-xml.driver | Should -BeLike 'pwsh -NoProfile -File "*/Merge-D365XmlFile.ps1"*'
        (& git -C $origin show "daily-build:$file") -join "`n" | Should -BeExactly "A=1`nD=4`nE=5`nY=9"
    }
}
