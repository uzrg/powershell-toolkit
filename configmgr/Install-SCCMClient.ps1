<#
.SYNOPSIS
    Installs the MECM/SCCM client and assigns the site code based on the
    computer's membership in pre-defined Active Directory OUs.

.DESCRIPTION
    Phase 0 - Resolves the local computer's AD object and parent OU, then assigns
              the target site code if the OU matches a configured pattern.
    Phase 1 - Discovers the Management Point for the target site from AD's
              published System Management container, then validates it
              (enabled in AD + reachable).
    Phase 2 - Downloads ccmsetup.exe from the MP, verifies its Authenticode
              signature, uninstalls any existing client, and installs the client
              against the assigned site.

.OUTPUTS
    PSCustomObject - exactly one result object on the success stream:
        ComputerName, AssignedSite, SiteCode, ManagementPoint, Result, Reason, ExitCode
    All diagnostics go to the Verbose/Warning streams and the file log
    (use -Verbose to see INFO/SUCCESS entries on the console).

.NOTES
    Author     : UZRG

    Site and Management Point are both discovered from Active Directory's
    published System Management container -- nothing about a specific site
    or server is hardcoded, so this script is reusable against any site a
    ConfigMgr hierarchy publishes to AD.

    Exit codes : 0 = success
                 1 = not domain joined            2 = domain info query failed
                 3 = AD computer object missing   4 = ADSI error (Phase 0)
                 5 = MP discovery/validation failed (no site, no MP object,
                     MP has no AD computer object, MP disabled, or MP unreachable)
                 6 = (unused)
                 7 = ccmsetup download failed     8 = uninstall failed / timed out
                 9 = install failed / timed out  10 = signature validation failed
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param ()


# ==============================================================================
#  CONFIGURATION
# ==============================================================================
#  LABSiteCode   : fallback site code used only if the OU doesn't match any
#                  pattern below AND no site objects are published in AD at
#                  all (last-resort default, not a hardcoded MP/target).
#  LABOUPatterns : OU path patterns (matched as wildcards against the DN).
#
#  TODO: long term, load this from an external .json file (e.g. -ConfigPath
#        parameter) instead of the embedded here-string. Kept inline for now.
# ==============================================================================

$configJson = @"
{
  "LABSiteCode": "MHL",
  "LABOUPatterns": [
    "*/DOMAIN CONTROLLERS/*",
    "*/LABOU/*"
  ]
}
"@

$Config = $configJson | ConvertFrom-Json


# ==============================================================================
#  INITIALIZATION & LOGGING
# ==============================================================================

$destDir       = "C:\Tools\ccmsetup"
$scriptLogPath = "$destDir\Install-SCCMClient.log"

if (-not (Test-Path $destDir)) {
    New-Item -Path $destDir -ItemType Directory -Force | Out-Null
}

# ------------------------------------------------------------------------------
# Write-Log : timestamped entry to the script log file and the proper console
# stream. The success stream is reserved for the tool's result object, so
# INFO/SUCCESS go to Verbose and WARNING/ERROR go to Warning. ERROR
# deliberately maps to Write-Warning rather than Write-Error: real errors
# terminate via Stop-Deployment (result object + exit code), so this avoids
# double error reporting.
# ------------------------------------------------------------------------------
function Write-Log {
    param (
        [Parameter(Mandatory = $true)]
        [string] $Message,

        [ValidateSet("INFO", "SUCCESS", "WARNING", "ERROR")]
        [string] $Level = "INFO"
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry  = "[$timestamp] [$Level] $Message"

    Add-Content -Path $scriptLogPath -Value $logEntry -ErrorAction SilentlyContinue

    switch ($Level) {
        'ERROR'   { Write-Warning $logEntry }
        'WARNING' { Write-Warning $logEntry }
        default   { Write-Verbose $logEntry }
    }
}

# ------------------------------------------------------------------------------
# Stop-Deployment : emits the single result object (the tool's real output),
# logs the outcome, and exits with the given code. Used on EVERY exit path so
# callers always get one composable object back:
#
#   Invoke-Command -ComputerName $fleet -FilePath .\Install-SCCMClient.ps1 |
#       Where-Object Result -ne 'Success'
# ------------------------------------------------------------------------------
function Stop-Deployment {
    param (
        [Parameter(Mandatory = $true)]
        [int] $ExitCode,

        [Parameter(Mandatory = $true)]
        [string] $Reason
    )

    $level = if ($ExitCode -eq 0) { "SUCCESS" } else { "ERROR" }
    Write-Log "Exit $ExitCode : $Reason" $level

    [PSCustomObject]@{
        ComputerName    = $env:COMPUTERNAME
        AssignedSite    = $script:AssignedSiteCode
        SiteCode        = $script:SMSSiteCode
        ManagementPoint = $script:SCCMMgmtPoint
        Result          = if ($ExitCode -eq 0) { 'Success' } else { 'Failed' }
        Reason          = $Reason
        ExitCode        = $ExitCode
    }

    exit $ExitCode
}

# ------------------------------------------------------------------------------
# Wait-CcmSetupResult : waits for ccmsetup to report its exit code in the log.
# Only inspects log lines written after the operation started ($SkipLines
# snapshot), so a stale "return code 0" line from a previous run can never
# satisfy the wait, and gives up after $TimeoutMinutes instead of looping
# forever.
#
#   Return codes treated as success : 0 (ok), 7 (ok, reboot required).
#   Anything else                   : logged as ERROR, returns $false.
# ------------------------------------------------------------------------------
function Wait-CcmSetupResult {
    param (
        [Parameter(Mandatory = $true)]
        [string] $LogPath,

        [Parameter(Mandatory = $true)]
        [int] $SkipLines,           # log line count captured before launching ccmsetup

        [Parameter(Mandatory = $true)]
        [string] $Operation,        # "installation" / "uninstallation"

        [int] $TimeoutMinutes = 30
    )

    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)

    while ((Get-Date) -lt $deadline) {

        if (Test-Path $LogPath) {

            $allLines = @(Get-Content $LogPath -ErrorAction SilentlyContinue)

            # If ccmsetup rotated/reset the log, our offset is stale - rescan from the top.
            if ($allLines.Count -lt $SkipLines) { $SkipLines = 0 }

            $newLines = $allLines | Select-Object -Skip $SkipLines
            $exitLine = $newLines |
                        Select-String 'CcmSetup is exiting with return code (\d+)' |
                        Select-Object -Last 1

            if ($exitLine) {
                $code = [int]$exitLine.Matches[0].Groups[1].Value

                switch ($code) {
                    0       { Write-Log "ccmsetup $Operation completed successfully (return code 0)." "SUCCESS"
                              return $true }
                    7       { Write-Log "ccmsetup $Operation completed - reboot required (return code 7)." "WARNING"
                              return $true }
                    default { Write-Log "ccmsetup $Operation failed with return code $code." "ERROR"
                              return $false }
                }
            }
        }

        Write-Log "Waiting for $Operation to complete..." "INFO"
        Start-Sleep -Seconds 15
    }

    Write-Log "Timed out after $TimeoutMinutes minutes waiting for $Operation to complete." "ERROR"
    return $false
}

Write-Log "=== Starting SCCM Client Installation Script ===" "INFO"


# ==============================================================================
#  PHASE 0 : MACHINE IDENTITY & SITE ASSIGNMENT
# ==============================================================================

Write-Log "--- Phase 0: Machine Identity ---" "INFO"

# --- Confirm domain membership ------------------------------------------------
try {
    $ComputerSystem = Get-CimInstance -ClassName Win32_ComputerSystem

    if ($ComputerSystem.PartOfDomain -ne $true) {
        Stop-Deployment -ExitCode 1 -Reason "Machine is not joined to an AD domain; AD queries cannot be performed."
    }

    $DomainName = $ComputerSystem.Domain
}
catch {
    Stop-Deployment -ExitCode 2 -Reason "Failed to retrieve local system domain information: $_"
}

# --- Locate this computer's AD object and derive its OU path -------------------
try {
    $ComputerName   = $env:COMPUTERNAME
    $SamAccountName = "$ComputerName$"
    $Phase0Searcher = [adsisearcher]"(&(objectCategory=Computer)(sAMAccountName=$SamAccountName))"

    $AdResult = $Phase0Searcher.FindOne()

    if ($null -eq $AdResult) {
        Stop-Deployment -ExitCode 3 -Reason "Could not find AD object for computer: $ComputerName."
    }

    # OU path = the DN minus its leading "CN=<name>," component.
    $DN         = $AdResult.Properties.distinguishedname[0]
    $CommaIndex = $DN.IndexOf(',')

    if ($CommaIndex -gt 0) {
        $OUPath = $DN.Substring($CommaIndex + 1)
    }
    else {
        $OUPath = "Unknown (Could not parse DN)"
    }

    Write-Log "Computer Name : $ComputerName" "INFO"
    Write-Log "Domain        : $DomainName"   "INFO"
    Write-Log "Computer DN   : $DN"           "INFO"
    Write-Log "Belongs to OU : $OUPath"       "INFO"
}
catch {
    Stop-Deployment -ExitCode 4 -Reason "An unexpected error occurred during ADSI query in Phase 0: $_"
}

# --- Assign site code from OU pattern match ------------------------------------
$AssignedSiteCode = "OTHER"   # default when no pattern matches

foreach ($pattern in $Config.LABOUPatterns) {

    # Convert "*/LABOU/*" to the -like wildcard "*LABOU*".
    $psPattern = $pattern -replace '/', '*' -replace '\*\*', '*'

    if ($OUPath -like $psPattern) {
        $AssignedSiteCode = $Config.LABSiteCode   # site code sourced from JSON config

        Write-Log "OU Path matches JSON pattern '$pattern'." "INFO"
        Write-Log "Machine assigned to SCCM Site Code: $($Config.LABSiteCode)" "SUCCESS"
        break
    }
}

if ($AssignedSiteCode -eq "OTHER") {
    Write-Log "OU Path does not match any LABOUPatterns. Will fall back to the first site published in AD." "WARNING"
}


# ==============================================================================
#  PHASE 1 : DISCOVER & VALIDATE THE MANAGEMENT POINT (AD-published, no
#            hardcoded site/MP)
# ==============================================================================

Write-Log "--- Phase 1: Discovering Management Point from AD ---" "INFO"

$domainDN  = ([ADSI]"LDAP://RootDSE").defaultNamingContext
$sysMgmtDN = "CN=System Management,CN=System,$domainDN"

try {
    $sysMgmtRoot = [ADSI]"LDAP://$sysMgmtDN"
    # Force a bind attempt now, so a missing container fails here with a clear
    # reason instead of surfacing as a confusing empty FindOne() below.
    $null = $sysMgmtRoot.distinguishedName
}
catch {
    Stop-Deployment -ExitCode 5 -Reason "System Management container not found in AD ($sysMgmtDN): $_"
}

# --- Resolve the target site code: OU-assigned, or the first published site if none matched ---
if ($AssignedSiteCode -eq "OTHER") {
    $siteSearcher = New-Object System.DirectoryServices.DirectorySearcher($sysMgmtRoot)
    $siteSearcher.Filter = "(objectClass=mSSMSSite)"
    $siteSearcher.PropertiesToLoad.AddRange(@("mSSMSSiteCode"))
    $firstSite = $siteSearcher.FindOne()

    if (-not $firstSite) {
        Stop-Deployment -ExitCode 5 -Reason "No OU match, and no published site objects (mSSMSSite) found in AD to fall back to."
    }

    $SMSSiteCode = $firstSite.Properties["mSSMSSiteCode"][0]
    Write-Log "OU did not match a configured pattern; falling back to first published site in AD: $SMSSiteCode" "WARNING"
}
else {
    $SMSSiteCode = $AssignedSiteCode
}

# --- Find the published Management Point object for that site --------------------
$mpSearcher = New-Object System.DirectoryServices.DirectorySearcher($sysMgmtRoot)
$mpSearcher.Filter = "(&(objectClass=mSSMSManagementPoint)(cn=SMS-MP-$SMSSiteCode-*))"
$mpSearcher.PropertiesToLoad.AddRange(@("mSSMSMPName"))
$mpResult = $mpSearcher.FindOne()

if (-not $mpResult) {
    Stop-Deployment -ExitCode 5 -Reason "No published Management Point object (SMS-MP-$SMSSiteCode-*) found in AD's System Management container."
}

$ManagementPoint = $mpResult.Properties["mSSMSMPName"][0]
Write-Log "Discovered Management Point '$ManagementPoint' from AD for site '$SMSSiteCode'." "SUCCESS"

# --- Validate the discovered MP (computer object exists, enabled, reachable) -----
$ShortName      = $ManagementPoint.Split('.')[0]
$Phase1Searcher = New-Object System.DirectoryServices.DirectorySearcher([ADSI]"LDAP://$domainDN")
$Phase1Searcher.PropertiesToLoad.Add("useraccountcontrol") > $null
$Phase1Searcher.Filter = "(&(objectCategory=computer)(name=$ShortName))"

$adComputer = $Phase1Searcher.FindOne()
if (-not $adComputer) {
    Stop-Deployment -ExitCode 5 -Reason "Management point '$ManagementPoint' has no AD computer object."
}

$uac        = $adComputer.Properties["useraccountcontrol"][0]
$isDisabled = ($uac -band 2) -eq 2
if ($isDisabled) {
    Stop-Deployment -ExitCode 5 -Reason "Management point '$ManagementPoint' AD account is disabled."
}

$isLive = Test-Connection -ComputerName $ManagementPoint -Count 1 -Quiet -ErrorAction SilentlyContinue
if (-not $isLive) {
    Stop-Deployment -ExitCode 5 -Reason "Management point '$ManagementPoint' is not reachable."
}

Write-Log "Validated: '$ManagementPoint' is online and enabled." "SUCCESS"


# ==============================================================================
#  PHASE 2 : EXECUTE INSTALL
# ==============================================================================

Write-Log "--- Phase 2: Execution ---" "INFO"

# --- Installation variables -----------------------------------------------------
$SCCMMgmtPoint = $ManagementPoint
$url           = "http://$($SCCMMgmtPoint)/CCM_Client/ccmsetup.exe"
$destFile      = "$destDir\ccmsetup.exe"
$logPath       = "C:\Windows\ccmsetup\Logs\ccmsetup.log"

Write-Log "Target Management Point : $SCCMMgmtPoint" "INFO"
Write-Log "Target Site Code        : $SMSSiteCode"   "INFO"
Write-Log "Download URL            : $url"           "INFO"

# --- Download ccmsetup.exe ------------------------------------------------------
Write-Log "Downloading ccmsetup.exe..." "INFO"

try {
    Invoke-WebRequest -Uri $url -OutFile $destFile -UseBasicParsing
    Write-Log "Download successful." "SUCCESS"
}
catch {
    Stop-Deployment -ExitCode 7 -Reason "Failed to download ccmsetup.exe: $($_.Exception.Message)"
}

# --- Verify the downloaded binary is Microsoft-signed before running it ---------
$sig = Get-AuthenticodeSignature -FilePath $destFile

if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
    Stop-Deployment -ExitCode 10 -Reason "ccmsetup.exe failed signature validation (Status: $($sig.Status), Signer: $($sig.SignerCertificate.Subject))"
}
Write-Log "ccmsetup.exe signature valid (signed by Microsoft)." "SUCCESS"

# --- Uninstall existing client (if present) --------------------------------------
if (Test-Path "C:\Windows\ccmsetup\ccmsetup.exe") {

    Write-Log "Existing client found. Initiating uninstall..." "WARNING"

    # Snapshot the log size before launching, so an old "return code 0" line
    # from a previous run can't satisfy the wait loop.
    $preOpLines = 0
    if (Test-Path $logPath) {
        $preOpLines = @(Get-Content $logPath -ErrorAction SilentlyContinue).Count
    }

    Start-Process -FilePath "C:\Windows\ccmsetup\ccmsetup.exe" -ArgumentList "/uninstall" -Wait

    if (-not (Wait-CcmSetupResult -LogPath $logPath -SkipLines $preOpLines -Operation "uninstallation")) {
        Stop-Deployment -ExitCode 8 -Reason "Uninstall of existing client failed or timed out."
    }
}

# --- Install the SCCM client ------------------------------------------------------
Write-Log "Installing SCCM Client..." "INFO"

# ccmsetup.log is not rotated/cleared between runs, so snapshot its current line
# count before launching -- otherwise a stale failure line from a previous
# attempt could be misread as belonging to this run.
$preOpLines = 0
if (Test-Path $logPath) {
    $preOpLines = @(Get-Content $logPath -ErrorAction SilentlyContinue).Count
}

# NOTE: SMSMP=/FSP= are MSI properties for the installed client's persisted config;
# ccmsetup's OWN bootstrap/content-fetch phase (the /runservice background process)
# needs the separate /mp: switch, or it falls back to AD-based MP discovery and
# fails with 0x80004005 if that discovery doesn't resolve for some reason.
Start-Process -FilePath $destFile -ArgumentList "/mp:$SCCMMgmtPoint SMSSITECODE=$SMSSiteCode SMSMP=$SCCMMgmtPoint FSP=$SCCMMgmtPoint" -Wait

# The foreground ccmsetup.exe process above hands off to a background "ccmsetup
# /runservice" process and exits almost immediately regardless of whether that
# background install ultimately succeeds -- its own "exiting with return code 0"
# in the log is NOT proof of a working client. Poll for the CcmExec service
# instead, which only exists once the client MSI has actually installed.
Write-Log "Waiting for CcmExec service to appear (background client install)..." "INFO"

$installDeadline = (Get-Date).AddMinutes(30)
$clientInstalled = $false

while ((Get-Date) -lt $installDeadline) {
    if (Get-Service -Name CcmExec -ErrorAction SilentlyContinue) {
        $clientInstalled = $true
        break
    }

    # Fail fast if ccmsetup itself has already given up -- only look at lines
    # written since this install started (see stale-log note above).
    if (Test-Path $logPath) {
        $allLines = @(Get-Content $logPath -ErrorAction SilentlyContinue)
        if ($allLines.Count -lt $preOpLines) { $preOpLines = 0 }

        $failLine = $allLines | Select-Object -Skip $preOpLines |
                    Select-String 'CcmSetup failed with error code (0x[0-9A-Fa-f]+)' |
                    Select-Object -Last 1
        if ($failLine) {
            Stop-Deployment -ExitCode 9 -Reason "ccmsetup background install failed: $($failLine.Matches[0].Groups[1].Value)"
        }
    }

    Start-Sleep -Seconds 15
}

if (-not $clientInstalled) {
    Stop-Deployment -ExitCode 9 -Reason "Timed out after 30 minutes waiting for CcmExec service to appear."
}

Write-Log "CcmExec service found - client installed." "SUCCESS"

Write-Log "=== SCCM Client Installation Script Finished ===" "INFO"
Stop-Deployment -ExitCode 0 -Reason "Client installed against site $SMSSiteCode via $SCCMMgmtPoint."
