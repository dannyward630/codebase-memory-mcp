<#
.SYNOPSIS
Create a protected per-user temp root and print its path.

.DESCRIPTION
The daemon and install-flow suites fail closed on the MSYS-shared /tmp and on a
runner's inherited LocalAppData\Temp ACLs: both grant mutation rights to
Authenticated Users, which the launcher/daemon trust policy correctly refuses.
Running them there produces security refusals, not test signal. Every venue
therefore gives the harness a per-user root beneath the profile carrying an
owner-stamped, protected current-SID DACL.

This is the single implementation. It was duplicated between
.github/workflows/_test.yml and test-infrastructure/vm/vm-run-tests.sh - which
let the two venues drift - and _soak.yml carried no copy at all, so CI soaked
under the default runner TEMP while the local soak ran hardened.

.PARAMETER Prefix
Directory-name prefix for the root. Also selects what -PruneStale sweeps, so
each venue keeps its own namespace.

.PARAMETER ProtectDir
Extra directories to create and stamp with the same protected DACL. The
workspace drive root grants Authenticated Users Modify by inheritance - a shape
real user checkouts under the profile do not have - so build outputs living
there need the same treatment or the activation transaction's source-directory
policy refuses them.

.PARAMETER PruneStale
Remove earlier protected roots owned by this user with the same prefix and a
generated GUID suffix. Intended for the long-lived VM, where roots accumulate.
#>
[CmdletBinding()]
param(
    [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9._-]*\z')]
    [string]$Prefix = 'cbm-tmp-',
    [string[]]$ProtectDir = @(),
    [switch]$PruneStale
)

$ErrorActionPreference = 'Stop'

# Git Bash can pass a module path from a different PowerShell installation.
$securityModule = Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1'
Import-Module -Name $securityModule

$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
if ($PruneStale) {
    $profileDirectory = Get-Item -LiteralPath $env:USERPROFILE
    $rootName = '\A' + [regex]::Escape($Prefix) + '[0-9a-f]{32}\z'
    foreach ($candidate in Get-ChildItem -LiteralPath $profileDirectory.FullName -Directory -Filter "$Prefix*") {
        if ($candidate.Name -cnotmatch $rootName -or $candidate.Parent.FullName -ne $profileDirectory.FullName -or
            ($candidate.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            continue
        }
        $acl = Microsoft.PowerShell.Security\Get-Acl -LiteralPath $candidate.FullName -ErrorAction SilentlyContinue
        if ($acl -and $acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]) -eq $sid) {
            Remove-Item -LiteralPath $candidate.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
    $sid,
    [System.Security.AccessControl.FileSystemRights]::FullControl,
    ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
    [System.Security.AccessControl.PropagationFlags]::None,
    [System.Security.AccessControl.AccessControlType]::Allow)

function Set-ProtectedAcl([string]$Path) {
    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule($rule) | Out-Null
    Microsoft.PowerShell.Security\Set-Acl -LiteralPath $Path -AclObject $acl
}

$root = Join-Path $env:USERPROFILE ($Prefix + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    Set-ProtectedAcl $root

    foreach ($dir in $ProtectDir) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-ProtectedAcl $dir
    }
} catch {
    try {
        [IO.Directory]::Delete($root)
    } catch {
        Write-Warning "Could not remove the temporary root at $root after setup failed."
    }
    throw
}

Write-Output $root
