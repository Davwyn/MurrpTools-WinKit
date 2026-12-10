#requires -version 5.1

<#
.SYNOPSIS
    Curates WinPE driver packages from a raw OEM driver repository.
    Note: This script was written by AI

.DESCRIPTION
    Scans OEMDriverStore for INF-based drivers, selects approved WinPE
    driver classes, performs conservative deduplication, copies selected
    package directories into WinPE_Drivers, and produces CSV manifests.

    Deduplication is intentionally conservative. Two drivers are considered
    duplicates only when they have the same:
      - Driver class
      - Provider
      - Original INF filename
      - Set of PnP identifiers found in the INF

    Within an exact duplicate group, the package with the highest DriverVer
    version is selected. Driver date is used as the secondary comparison.

    Packages with differing PnP ID coverage are retained even if they have
    the same INF filename.

.NOTES
    Compatible with Windows PowerShell 5.1.

    Run from an elevated Windows PowerShell session if the source or
    destination permissions require elevation.
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$SourcePath = '.\OEMDriverStore',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$DestinationPath = '.\WinPE_Drivers',

    [Parameter()]
    [ValidateSet('Net', 'SCSIAdapter', 'HDC')]
    [string[]]$AllowedClass = @(
        'Net'
        'SCSIAdapter'
        'HDC'
    ),

    [Parameter()]
    [switch]$CleanDestination,

    [Parameter()]
    [switch]$IncludeUnsigned,

    [Parameter()]
    [switch]$SkipSignatureValidation
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Resolve-FullPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Get-RelativePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$BasePath,

        [Parameter()]
        [AllowEmptyString()]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }

    $BaseFullPath = [IO.Path]::GetFullPath($BasePath).TrimEnd('\') + '\'
    $TargetFullPath = [IO.Path]::GetFullPath($Path)

    $BaseUri = New-Object System.Uri($BaseFullPath)
    $TargetUri = New-Object System.Uri($TargetFullPath)

    [Uri]::UnescapeDataString(
        $BaseUri.MakeRelativeUri($TargetUri).ToString()
    ).Replace('/', '\')
}

function Read-InfText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$LiteralPath
    )

    # INF files are commonly ANSI or UTF-16. StreamReader performs BOM
    # detection and otherwise uses the active ANSI-compatible default.
    $Reader = New-Object System.IO.StreamReader(
        $LiteralPath,
        [System.Text.Encoding]::Default,
        $true
    )

    try {
        $Reader.ReadToEnd()
    }
    finally {
        $Reader.Dispose()
    }
}

function Remove-InfComment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Line
    )

    # Remove comments beginning with a semicolon, unless the semicolon is
    # inside a quoted string.
    $InQuote = $false

    for ($Index = 0; $Index -lt $Line.Length; $Index++) {
        if ($Line[$Index] -eq '"') {
            $InQuote = -not $InQuote
            continue
        }

        if (($Line[$Index] -eq ';') -and (-not $InQuote)) {
            return $Line.Substring(0, $Index)
        }
    }

    return $Line
}

function ConvertFrom-InfStringTable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $Strings = @{}
    $CurrentSection = ''

    foreach ($RawLine in ($Text -split "`r?`n")) {
        $Line = (Remove-InfComment -Line $RawLine).Trim()

        if (-not $Line) {
            continue
        }

        if ($Line -match '^\[(.+?)\]$') {
            $CurrentSection = $Matches[1].Trim()
            continue
        }

        if ($CurrentSection -notmatch '^Strings(?:\..+)?$') {
            continue
        }

        if ($Line -match '^\s*([^=]+?)\s*=\s*(.*?)\s*$') {
            $Name = $Matches[1].Trim()
            $Value = $Matches[2].Trim().Trim('"')

            if (-not $Strings.ContainsKey($Name)) {
                $Strings[$Name] = $Value
            }
        }
    }

    return $Strings
}

function Resolve-InfTokens {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Value,

        [Parameter(Mandatory)]
        [hashtable]$Strings
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ''
    }

    $Resolved = $Value.Trim().Trim('"')

    # Resolve nested INF string tokens over a maximum of ten passes.
    for ($Pass = 0; $Pass -lt 10; $Pass++) {
        $PreviousValue = $Resolved

        $Resolved = [regex]::Replace(
            $Resolved,
            '%([^%]+)%',
            {
                param($Match)

                $TokenName = $Match.Groups[1].Value

                if ($Strings.ContainsKey($TokenName)) {
                    return [string]$Strings[$TokenName]
                }

                # Preserve unresolved tokens rather than discarding them.
                return $Match.Value
            }
        )

        # Stop when the replacement pass made no change.
        if ($Resolved -ceq $PreviousValue) {
            break
        }
    }

    return $Resolved.Trim().Trim('"')
}

function Get-InfDirective {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [hashtable]$Strings
    )

    $Pattern = '(?im)^\s*' + [regex]::Escape($Name) + '\s*=\s*([^;\r\n]+)'
    $Match = [regex]::Match($Text, $Pattern)

    if (-not $Match.Success) {
        return ''
    }

    Resolve-InfTokens -Value $Match.Groups[1].Value -Strings $Strings
}

function ConvertTo-DriverVersion {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -match '(\d+(?:\.\d+){1,3})') {
        try {
            return [version]$Matches[1]
        }
        catch {
            return [version]'0.0.0.0'
        }
    }

    return [version]'0.0.0.0'
}

function ConvertTo-DriverDate {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -match '^\s*([^,]+)') {
        $DateText = $Matches[1].Trim()
        $ParsedDate = [datetime]::MinValue

        $Cultures = @(
            [Globalization.CultureInfo]::GetCultureInfo('en-US')
            [Globalization.CultureInfo]::InvariantCulture
        )

        foreach ($Culture in $Cultures) {
            if ([datetime]::TryParse(
                $DateText,
                $Culture,
                [Globalization.DateTimeStyles]::None,
                [ref]$ParsedDate
            )) {
                return $ParsedDate
            }
        }
    }

    return [datetime]::MinValue
}

function Get-InfPnpId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text,

        [Parameter(Mandatory)]
        [hashtable]$Strings
    )

    $Identifiers = New-Object 'System.Collections.Generic.HashSet[string]' (
        [StringComparer]::OrdinalIgnoreCase
    )

    $CurrentSection = ''

    foreach ($RawLine in ($Text -split "`r?`n")) {
        $Line = (Remove-InfComment -Line $RawLine).Trim()

        if (-not $Line) {
            continue
        }

        if ($Line -match '^\[(.+?)\]$') {
            $CurrentSection = $Matches[1].Trim()
            continue
        }

        # PnP model sections contain entries with this general format:
        # Description = InstallSection, HardwareID, CompatibleID...
        #
        # This excludes directive-heavy sections and extracts IDs from the
        # comma-separated fields after the install-section field.
        if ($Line -notmatch '=') {
            continue
        }

        $Parts = $Line -split '=', 2

        if ($Parts.Count -ne 2) {
            continue
        }

        $RightSide = $Parts[1].Trim()

        if ($RightSide -notmatch ',') {
            continue
        }

        $Fields = $RightSide -split ','

        if ($Fields.Count -lt 2) {
            continue
        }

        for ($Index = 1; $Index -lt $Fields.Count; $Index++) {
            $Candidate = Resolve-InfTokens `
                -Value $Fields[$Index] `
                -Strings $Strings

            $Candidate = $Candidate.Trim().Trim('"')

            # Match common PnP enumerators while avoiding service directives,
            # copy-file names, registry entries, and section references.
            if ($Candidate -match '^(?i)(PCI|PCIROOT|USB|USB4|HID|ACPI|ROOT|SCSI|IDE|STORAGE|SD|SWD|BTH|I2C|SPI|VMBUS|HTREE)\\') {
                [void]$Identifiers.Add($Candidate.ToUpperInvariant())
            }
        }
    }

    @($Identifiers | Sort-Object)
}

function Get-InfSignatureStatus {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowEmptyString()]
        [string]$CatalogPath
    )

    if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
        return [PSCustomObject]@{
            Status = 'NoCatalog'
            Signer = ''
            Issuer = ''
        }
    }

    if (-not (Test-Path -LiteralPath $CatalogPath -PathType Leaf)) {
        return [PSCustomObject]@{
            Status = 'CatalogMissing'
            Signer = ''
            Issuer = ''
        }
    }

    $Signature = Get-AuthenticodeSignature -LiteralPath $CatalogPath

    [PSCustomObject]@{
        Status = [string]$Signature.Status
        Signer = if ($Signature.SignerCertificate) {
            $Signature.SignerCertificate.Subject
        }
        else {
            ''
        }
        Issuer = if ($Signature.SignerCertificate) {
            $Signature.SignerCertificate.Issuer
        }
        else {
            ''
        }
    }
}

function Get-DirectoryHash {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$LiteralPath
    )

    $Root = [IO.Path]::GetFullPath($LiteralPath).TrimEnd('\')
    $Builder = New-Object Text.StringBuilder

    $Files = Get-ChildItem -LiteralPath $Root -File -Recurse |
        Sort-Object FullName

    foreach ($File in $Files) {
        $RelativePath = $File.FullName.Substring($Root.Length).TrimStart('\')
        $FileHash = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash

        [void]$Builder.AppendLine(
            ('{0}|{1}|{2}' -f $RelativePath.ToLowerInvariant(), $File.Length, $FileHash)
        )
    }

    $Bytes = [Text.Encoding]::UTF8.GetBytes($Builder.ToString())
    $Sha256 = [Security.Cryptography.SHA256]::Create()

    try {
        ([BitConverter]::ToString($Sha256.ComputeHash($Bytes))).Replace('-', '')
    }
    finally {
        $Sha256.Dispose()
    }
}

function Get-SafeName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Value,

        [Parameter()]
        [int]$MaximumLength = 60
    )

    $SafeName = $Value -replace '[^\w\.-]', '_'
    $SafeName = $SafeName.Trim('_', '.', ' ')

    if (-not $SafeName) {
        $SafeName = 'Unknown'
    }

    if ($SafeName.Length -gt $MaximumLength) {
        $SafeName = $SafeName.Substring(0, $MaximumLength)
    }

    return $SafeName
}

$SourceRoot = Resolve-FullPath -Path $SourcePath
$DestinationRoot = Resolve-FullPath -Path $DestinationPath
$ReportParent = Split-Path -Path $DestinationRoot -Parent

if (-not (Test-Path -LiteralPath $SourceRoot -PathType Container)) {
    throw "Source directory does not exist: $SourceRoot"
}

if ($SourceRoot.TrimEnd('\') -eq $DestinationRoot.TrimEnd('\')) {
    throw 'SourcePath and DestinationPath must be different directories.'
}

if ($DestinationRoot.StartsWith(
    $SourceRoot.TrimEnd('\') + '\',
    [StringComparison]::OrdinalIgnoreCase
)) {
    throw 'DestinationPath must not be located inside SourcePath.'
}

if (-not (Test-Path -LiteralPath $ReportParent -PathType Container)) {
    New-Item -Path $ReportParent -ItemType Directory -Force | Out-Null
}

if (Test-Path -LiteralPath $DestinationRoot) {
    $ExistingItems = @(Get-ChildItem -LiteralPath $DestinationRoot -Force)

    if ($ExistingItems.Count -gt 0) {
        if ($CleanDestination) {
            if ($PSCmdlet.ShouldProcess(
                $DestinationRoot,
                'Remove existing curated driver output'
            )) {
                Remove-Item -LiteralPath $DestinationRoot -Recurse -Force
            }
        }
        else {
            throw "Destination is not empty. Use -CleanDestination to replace it: $DestinationRoot"
        }
    }
}

New-Item -Path $DestinationRoot -ItemType Directory -Force | Out-Null

$SelectedReportPath = Join-Path $DestinationPath 'WinPE_Drivers.csv'
$RejectedReportPath = Join-Path $DestinationPath 'WinPE_Drivers-Rejected.csv'
$DuplicateReportPath = Join-Path $DestinationPath 'WinPE_Drivers-Duplicates.csv'
$InfManifestPath = Join-Path $DestinationPath 'WinPE_Drivers.txt'

Write-Host "Scanning INF files under '$SourceRoot'..." -ForegroundColor Cyan

$InfFiles = @(
    Get-ChildItem -LiteralPath $SourceRoot -Filter '*.inf' -File -Recurse
)

if ($InfFiles.Count -eq 0) {
    throw "No INF files were found under '$SourceRoot'."
}

$DriverRecords = New-Object System.Collections.Generic.List[object]
$RecordNumber = 0

foreach ($InfFile in $InfFiles) {
    $RecordNumber++

    Write-Progress `
        -Activity 'Analyzing OEM driver repository' `
        -Status $InfFile.FullName `
        -PercentComplete (($RecordNumber / $InfFiles.Count) * 100)

    try {
        $Text = Read-InfText -LiteralPath $InfFile.FullName
        $Strings = ConvertFrom-InfStringTable -Text $Text

        $Class = Get-InfDirective -Text $Text -Name 'Class' -Strings $Strings
        $ClassGuid = Get-InfDirective -Text $Text -Name 'ClassGuid' -Strings $Strings
        $Provider = Get-InfDirective -Text $Text -Name 'Provider' -Strings $Strings
        $Catalog = Get-InfDirective -Text $Text -Name 'CatalogFile' -Strings $Strings
        $DriverVerRaw = Get-InfDirective -Text $Text -Name 'DriverVer' -Strings $Strings

        # If CatalogFile is decorated, such as CatalogFile.NTAMD64,
        # use it when the undecorated directive is absent.
        if (-not $Catalog) {
            $CatalogMatch = [regex]::Match(
                $Text,
                '(?im)^\s*CatalogFile(?:\.[^=\r\n]+)?\s*=\s*([^;\r\n]+)'
            )

            if ($CatalogMatch.Success) {
                $Catalog = Resolve-InfTokens `
                    -Value $CatalogMatch.Groups[1].Value `
                    -Strings $Strings
            }
        }

        $DriverVersion = ConvertTo-DriverVersion -Value $DriverVerRaw
        $DriverDate = ConvertTo-DriverDate -Value $DriverVerRaw
        $PnpIds = @(Get-InfPnpId -Text $Text -Strings $Strings)
        $PnpIdFingerprint = if ($PnpIds.Count -gt 0) {
            $JoinedIds = $PnpIds -join "`n"
            $Bytes = [Text.Encoding]::UTF8.GetBytes($JoinedIds)
            $HashAlgorithm = [Security.Cryptography.SHA256]::Create()

            try {
                ([BitConverter]::ToString(
                    $HashAlgorithm.ComputeHash($Bytes)
                )).Replace('-', '')
            }
            finally {
                $HashAlgorithm.Dispose()
            }
        }
        else {
            'NO-PNP-IDS'
        }

        $CatalogPath = if ($Catalog) {
            Join-Path $InfFile.DirectoryName $Catalog
        }
        else {
            ''
        }

        $Signature = if ($SkipSignatureValidation) {
            [PSCustomObject]@{
                Status = 'NotChecked'
                Signer = ''
                Issuer = ''
            }
        }
        else {
            Get-InfSignatureStatus -CatalogPath $CatalogPath
        }
        # Explicitly excluded drivers
        [string[]]$ExcludedInfName = @(
            'ansmw60e.inf'
            'amdwirelessbutton.inf'
            'rcraid.inf'
        )

        $Allowed = $AllowedClass -contains $Class
        $ExplicitlyExcluded = $ExcludedInfName -contains $InfFile.Name

        $Reason = if ($ExplicitlyExcluded) {
            'ExplicitlyExcluded'
        }
        elseif (-not $Allowed) {
            'ClassNotAllowed'
        }
        else {
            'Candidate'
        }

        # Exact duplicate grouping deliberately includes the INF filename and
        # the complete PnP-ID fingerprint. Differing hardware coverage is
        # therefore retained rather than discarded.
        $DuplicateIdentity = if ($PnpIdFingerprint -eq 'NO-PNP-IDS') {
            $InfFile.FullName.ToUpperInvariant()
        }
        else {
            $PnpIdFingerprint
        }

        $DuplicateKey = (
            '{0}|{1}|{2}|{3}' -f
            $Class.ToUpperInvariant(),
            $Provider.ToUpperInvariant(),
            $InfFile.Name.ToUpperInvariant(),
            $DuplicateIdentity
        )

        $DriverRecords.Add([PSCustomObject]@{
            SourceINF          = $InfFile.FullName
            SourceDirectory    = $InfFile.DirectoryName
            INFName            = $InfFile.Name
            Class              = $Class
            ClassGuid          = $ClassGuid
            Provider           = $Provider
            DriverVerRaw       = $DriverVerRaw
            DriverVersion      = $DriverVersion
            DriverDate         = $DriverDate
            Catalog            = $Catalog
            CatalogPath        = $CatalogPath
            SignatureStatus    = $Signature.Status
            Signer             = $Signature.Signer
            Issuer             = $Signature.Issuer
            PnpIdCount         = $PnpIds.Count
            PnpIDs             = $PnpIds -join ';'
            PnpIdFingerprint   = $PnpIdFingerprint
            DuplicateKey       = $DuplicateKey
            SelectionState     = $Reason
            Selected           = $false
            DuplicateOf        = ''
            DestinationFolder  = ''
            DestinationINF     = ''
            SourcePackageHash  = ''
        })
    }
    catch {
        $DriverRecords.Add([PSCustomObject]@{
            SourceINF          = $InfFile.FullName
            SourceDirectory    = $InfFile.DirectoryName
            INFName            = $InfFile.Name
            Class              = ''
            ClassGuid          = ''
            Provider           = ''
            DriverVerRaw       = ''
            DriverVersion      = [version]'0.0.0.0'
            DriverDate         = [datetime]::MinValue
            Catalog            = ''
            CatalogPath        = ''
            SignatureStatus    = 'AnalysisError'
            Signer             = ''
            Issuer             = ''
            PnpIdCount         = 0
            PnpIDs             = ''
            PnpIdFingerprint   = ''
            DuplicateKey       = ''
            SelectionState     = "AnalysisError: $($_.Exception.Message)"
            Selected           = $false
            DuplicateOf        = ''
            DestinationFolder  = ''
            DestinationINF     = ''
            SourcePackageHash  = ''
        })
    }
}

Write-Progress -Activity 'Analyzing OEM driver repository' -Completed

$Candidates = @(
    $DriverRecords | Where-Object SelectionState -eq 'Candidate'
)

# Select the highest version among exact duplicate groups.
foreach ($Group in ($Candidates | Group-Object DuplicateKey)) {
    $Ordered = @(
        $Group.Group |
            Sort-Object `
                @{ Expression = 'DriverVersion'; Descending = $true },
                @{ Expression = 'DriverDate'; Descending = $true },
                @{ Expression = 'SignatureStatus'; Descending = $false },
                @{ Expression = 'SourceINF'; Descending = $false }
    )

    $Winner = $Ordered[0]
    $Winner.Selected = $true
    $Winner.SelectionState = 'SelectedHighestVersion'

    foreach ($Duplicate in ($Ordered | Select-Object -Skip 1)) {
        $Duplicate.Selected = $false
        $Duplicate.SelectionState = 'SupersededExactDuplicate'
        $Duplicate.DuplicateOf = $Winner.SourceINF
    }
}

$SelectedDrivers = @(
    $DriverRecords |
        Where-Object Selected |
        Sort-Object Class, Provider, INFName, DriverVersion
)

$DriverRecords |
    Group-Object SelectionState |
    Sort-Object Count -Descending |
    Select-Object Count,Name |
    Format-Table -AutoSize

if ($SelectedDrivers.Count -eq 0) {
    throw 'No eligible driver packages were selected.'
}

Write-Host "Copying $($SelectedDrivers.Count) selected INF packages..." -ForegroundColor Cyan

$CopyNumber = 0

foreach ($Driver in $SelectedDrivers) {
    $CopyNumber++

    Write-Progress `
        -Activity 'Copying curated WinPE drivers' `
        -Status $Driver.SourceINF `
        -PercentComplete (($CopyNumber / $SelectedDrivers.Count) * 100)

    $ClassName = Get-SafeName -Value $Driver.Class
    $ProviderName = Get-SafeName -Value $Driver.Provider
    $InfName = Get-SafeName -Value ([IO.Path]::GetFileNameWithoutExtension($Driver.INFName))
    $VersionName = Get-SafeName -Value $Driver.DriverVersion.ToString()
    $IdentitySuffix = $Driver.PnpIdFingerprint.Substring(
        0,
        [Math]::Min(12, $Driver.PnpIdFingerprint.Length)
    )

    $DestinationPackage = Join-Path $DestinationRoot $ClassName
    $DestinationPackage = Join-Path $DestinationPackage $ProviderName
    $DestinationPackage = Join-Path $DestinationPackage (
        '{0}_{1}_{2}' -f $InfName, $VersionName, $IdentitySuffix
    )

    if ($PSCmdlet.ShouldProcess(
        $Driver.SourceDirectory,
        "Copy driver package to '$DestinationPackage'"
    )) {
        New-Item -Path $DestinationPackage -ItemType Directory -Force |
            Out-Null

        $SourceItems = Get-ChildItem -LiteralPath $Driver.SourceDirectory -Force

        foreach ($SourceItem in $SourceItems) {
            Copy-Item `
                -LiteralPath $SourceItem.FullName `
                -Destination $DestinationPackage `
                -Recurse `
                -Force
        }

        $DestinationInf = Join-Path $DestinationPackage $Driver.INFName

        if (-not (Test-Path -LiteralPath $DestinationInf -PathType Leaf)) {
            throw "Selected INF was not copied successfully: $DestinationInf"
        }

        $Driver.DestinationFolder = $DestinationPackage
        $Driver.DestinationINF = $DestinationInf
        $Driver.SourcePackageHash = Get-DirectoryHash `
            -LiteralPath $Driver.SourceDirectory
    }
}

Write-Progress -Activity 'Copying curated WinPE drivers' -Completed

$CommonReportProperties = @(
    'Selected'
    'SelectionState'
    'Class'
    'ClassGuid'
    'Provider'
    'INFName'
    'DriverVerRaw'
    @{
        Name = 'DriverVersion'
        Expression = { $_.DriverVersion.ToString() }
    }
    @{
        Name = 'DriverDate'
        Expression = {
            if ($_.DriverDate -gt [datetime]::MinValue) {
                $_.DriverDate.ToString('yyyy-MM-dd')
            }
            else {
                ''
            }
        }
    }
    'SignatureStatus'
    'Signer'
    'Issuer'
    'Catalog'
    'PnpIdCount'
    'PnpIDs'
    'PnpIdFingerprint'
    'SourceINF'
    'SourceDirectory'
    'SourcePackageHash'
    @{
        Name = 'DestinationINF'
        Expression = {
            Get-RelativePath -BasePath $DestinationRoot -Path $_.DestinationINF
        }
    }
    @{
        Name = 'DestinationFolder'
        Expression = {
            Get-RelativePath -BasePath $DestinationRoot -Path $_.DestinationFolder
        }
    }
    'DuplicateOf'
)

$SelectedDrivers |
    Select-Object $CommonReportProperties |
    Export-Csv `
        -LiteralPath $SelectedReportPath `
        -NoTypeInformation `
        -Encoding UTF8

$DriverRecords |
    Where-Object {
        $_.SelectionState -notin @(
            'Candidate'
            'SelectedHighestVersion'
            'SupersededExactDuplicate'
        )
    } |
    Select-Object $CommonReportProperties |
    Export-Csv `
        -LiteralPath $RejectedReportPath `
        -NoTypeInformation `
        -Encoding UTF8

$DriverRecords |
    Where-Object SelectionState -eq 'SupersededExactDuplicate' |
    Select-Object $CommonReportProperties |
    Export-Csv `
        -LiteralPath $DuplicateReportPath `
        -NoTypeInformation `
        -Encoding UTF8

$SelectedDrivers |
    ForEach-Object {
        Get-RelativePath -BasePath $DestinationRoot -Path $_.DestinationINF
    } |
    Sort-Object |
    Set-Content -LiteralPath $InfManifestPath -Encoding UTF8

$Summary = $DriverRecords |
    Group-Object SelectionState |
    Sort-Object Name |
    Select-Object Name, Count

Write-Host ''
Write-Host 'Driver curation completed.' -ForegroundColor Green
Write-Host "Source:               $SourceRoot"
Write-Host "Destination:          $DestinationRoot"
Write-Host "Selected report:      $SelectedReportPath"
Write-Host "Rejected report:      $RejectedReportPath"
Write-Host "Duplicate report:     $DuplicateReportPath"
Write-Host "Selected INF manifest: $InfManifestPath"
Write-Host ''
$Summary | Format-Table -AutoSize