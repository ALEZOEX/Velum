# Shared by the inert SCM fixture and the real desktop ZIP check.
function Assert-ACL([string]$path, [bool]$directory, [bool]$token, [switch]$Quiet) {
  $acl = Get-Acl -LiteralPath $path
  $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
  if ($owner -notin @('S-1-5-18', 'S-1-5-32-544') -or -not $acl.AreAccessRulesProtected) { throw "Unsafe owner/inheritance: $path" }
  $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
  $want = @{ 'S-1-5-18' = 0x1f01ff; 'S-1-5-32-544' = 0x1f01ff }
  $want[$identity.User.Value] = $(if ($token) { 0x120089 } else { 0x1200a9 })
  if ($rules.Count -ne $want.Count) { throw "Unexpected ACE count: $path" }
  foreach ($rule in $rules) {
    $sid = $rule.IdentityReference.Value
    $flags = $(if ($directory) { 3 } else { 0 })
    if (-not $want.ContainsKey($sid) -or [uint32]$rule.FileSystemRights -ne $want[$sid] -or
        $rule.AccessControlType -ne 'Allow' -or $rule.IsInherited -or
        [int]$rule.InheritanceFlags -ne $flags -or [int]$rule.PropagationFlags -ne 0) { throw "Unexpected ACE: $path : $rule" }
    $want.Remove($sid)
  }
  if ($want.Count -ne 0) { throw "Missing ACE: $path" }
  if (!$Quiet) { Write-Host "Verified descriptor: $path $($acl.Sddl)" }
}
