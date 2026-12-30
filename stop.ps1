$ErrorActionPreference='Stop'
$Root=$PSScriptRoot
. (Join-Path $Root 'guard-identity.ps1')
Stop-VerifiedGuard $Root
