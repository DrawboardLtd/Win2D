<#
.SYNOPSIS
  Takes the native PDBs out of a Win2D.uwp package, for the symbol store.

.DESCRIPTION
  .pipelines\Drawboard-Package.yml runs this before a publish run's push (and in a symbols-only run's FetchPackage
  stage) and keeps what it writes as the Win2D-symbols artifact. Its Symbols stage, the Drawboard monorepo's own
  Pdf/pipelines/templates/stages-publish-symbols.yml, then uploads every PDB inside every .appxsym in that artifact to
  the private winappdiagnostics/pdb container, where crash and hang dumps of Drawboard's apps are desymbolicated from.
  An .appxsym is a zip of PDBs, so this writes one, <OutputDirectory>\Win2D.uwp.<version>.appxsym, holding
  win-x86/, win-x64/ and win-arm64/Microsoft.Graphics.Canvas.pdb exactly as the package has them. The PDBs must be
  the package's own, byte for byte: a rebuild of the same commit makes PDBs with other ids, which no dump of an app
  that shipped the package would find.

  It fails when a platform the apps ship has no DLL or PDB. For each, it writes the symbol path a debugger asks
  for, read from the DLL's CodeView record (microsoft.graphics.canvas.pdb/<GUID><age>/microsoft.graphics.canvas.pdb,
  lower-case as the symbol store has it), so the log shows which key each upload has to land on.

.PARAMETER Package
  The .nupkg, or a folder holding exactly one (searched recursively).

.PARAMETER OutputDirectory
  Where to write the .appxsym. Created if missing.

.OUTPUTS
  The path of the .appxsym.
#>
param(
  [Parameter(Mandatory = $true)][string]$Package,
  [Parameter(Mandatory = $true)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$platforms = 'x86', 'x64', 'arm64'

if (Test-Path -LiteralPath $Package -PathType Container)
{
  $found = @(Get-ChildItem -LiteralPath $Package -Recurse -File -Filter '*.nupkg' | Where-Object { $_.Name -notlike '*.symbols.nupkg' })
  if ($found.Count -ne 1) { throw "$Package holds $($found.Count) .nupkg files, not one." }
  $Package = $found[0].FullName
}
$Package = (Resolve-Path -LiteralPath $Package).Path

# The symbol-server key of the PDB a PE image names: the GUID and age of its CodeView (RSDS) debug record.
function Get-PeSymbolKey([byte[]]$pe)
{
  $peOffset = [BitConverter]::ToInt32($pe, 0x3C)
  if ([BitConverter]::ToUInt32($pe, $peOffset) -ne 0x4550) { throw 'it is not a PE image' }
  $sectionCount = [BitConverter]::ToUInt16($pe, $peOffset + 6)
  $optionalSize = [BitConverter]::ToUInt16($pe, $peOffset + 20)
  $optional = $peOffset + 24
  # The data directories start at 96 in a PE32 optional header and 112 in a PE32+ one; the debug directory is the 7th.
  $directories = $optional + $(if ([BitConverter]::ToUInt16($pe, $optional) -eq 0x20B) { 112 } else { 96 })
  $debugRva = [BitConverter]::ToUInt32($pe, $directories + 6 * 8)
  $debugSize = [BitConverter]::ToUInt32($pe, $directories + 6 * 8 + 4)
  if ($debugRva -eq 0) { throw 'it has no debug directory' }

  $toFileOffset = {
    param([uint32]$rva)
    $sections = $optional + $optionalSize
    for ($i = 0; $i -lt $sectionCount; $i++)
    {
      $section = $sections + 40 * $i
      $virtualAddress = [BitConverter]::ToUInt32($pe, $section + 12)
      $virtualSize = [Math]::Max([BitConverter]::ToUInt32($pe, $section + 8), [BitConverter]::ToUInt32($pe, $section + 16))
      if ($rva -ge $virtualAddress -and $rva -lt $virtualAddress + $virtualSize)
      {
        return [int]($rva - $virtualAddress + [BitConverter]::ToUInt32($pe, $section + 20))
      }
    }
    throw "RVA 0x$('{0:X}' -f $rva) is in no section"
  }

  $debug = & $toFileOffset $debugRva
  for ($entry = $debug; $entry -lt $debug + $debugSize; $entry += 28)
  {
    if ([BitConverter]::ToUInt32($pe, $entry + 12) -ne 2) { continue }   # IMAGE_DEBUG_TYPE_CODEVIEW
    $record = [int][BitConverter]::ToUInt32($pe, $entry + 24)              # PointerToRawData
    if ([Text.Encoding]::ASCII.GetString($pe, $record, 4) -cne 'RSDS') { continue }
    $guid = [Guid]::new([byte[]]$pe[($record + 4)..($record + 19)])
    $age = [BitConverter]::ToUInt32($pe, $record + 20)
    return $guid.ToString('N').ToUpperInvariant() + $age.ToString('X')
  }
  throw 'it has no CodeView (RSDS) record'
}

Write-Host "Symbols from $Package"
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$zip = [IO.Compression.ZipFile]::OpenRead($Package)
try
{
  $nuspec = $zip.Entries | Where-Object { $_.FullName -notlike '*/*' -and $_.Name -like '*.nuspec' } | Select-Object -First 1
  if (-not $nuspec) { throw "$Package has no .nuspec." }
  $reader = New-Object IO.StreamReader($nuspec.Open())
  try { $metadata = ([xml]$reader.ReadToEnd()).package.metadata } finally { $reader.Dispose() }
  if ($metadata.id -ne 'Win2D.uwp') { throw "$Package is $($metadata.id), not Win2D.uwp." }
  $version = $metadata.version
  if ($version -notmatch '^[0-9A-Za-z.+-]+$') { throw "'$version' is not a package version." }

  $archivePath = Join-Path (Resolve-Path -LiteralPath $OutputDirectory).Path "Win2D.uwp.$version.appxsym"
  if (Test-Path -LiteralPath $archivePath) { Remove-Item -LiteralPath $archivePath -Force }
  $archive = [IO.Compression.ZipFile]::Open($archivePath, [IO.Compression.ZipArchiveMode]::Create)
  try
  {
    foreach ($platform in $platforms)
    {
      $dllEntry = $zip.GetEntry("runtimes/win-$platform/native/Microsoft.Graphics.Canvas.dll")
      $pdbEntry = $zip.GetEntry("runtimes/win-$platform/native/Microsoft.Graphics.Canvas.pdb")
      if (-not $dllEntry) { throw "Win2D.uwp $version has no runtimes/win-$platform/native/Microsoft.Graphics.Canvas.dll." }
      if (-not $pdbEntry -or $pdbEntry.Length -eq 0) { throw "Win2D.uwp $version has no runtimes/win-$platform/native/Microsoft.Graphics.Canvas.pdb." }

      $memory = New-Object IO.MemoryStream
      $stream = $dllEntry.Open()
      try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
      $key = Get-PeSymbolKey $memory.ToArray()

      $target = $archive.CreateEntry("win-$platform/Microsoft.Graphics.Canvas.pdb", [IO.Compression.CompressionLevel]::Optimal)
      $from = $pdbEntry.Open()
      $to = $target.Open()
      try { $from.CopyTo($to) } finally { $to.Dispose(); $from.Dispose() }
      Write-Host ("  {0,-6} microsoft.graphics.canvas.pdb/{1}/microsoft.graphics.canvas.pdb ({2:N0} bytes)" -f $platform, $key.ToLowerInvariant(), $pdbEntry.Length)
    }
  }
  finally
  {
    $archive.Dispose()
  }
}
finally
{
  $zip.Dispose()
}

Write-Host "Wrote $archivePath"
$archivePath
