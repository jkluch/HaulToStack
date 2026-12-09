<#
.SYNOPSIS
	Builds-out installer: stamps the mod version into About.xml and copies the mod to the
	RimWorld Mods folder(s), then zips it up for upload.

.DESCRIPTION
	Runs from the project's post-build event (see HaulToStack.csproj) and can also be run by
	hand - every parameter has a default derived from where this script lives, so
	".\Install.ps1 -Version 1.7.0.0" from the Source folder is a valid manual install.

	About.xml is stamped BEFORE it is copied, so the copy that lands in the
	game folder is correct.

	The mod files are copied into the target folder,
	overwriting existing files and leaving any extra files intact.

.PARAMETER ProjectDir
	The Source folder containing this script. Defaults to this script's own folder.

.PARAMETER ModName
	Folder name the mod is installed as, i.e. Mods\<ModName>. Defaults to the repo folder name.

.PARAMETER Version
	Sets <modVersion> in About\About.xml before copying.
	Pass nothing (or "") to leave About.xml alone.

.PARAMETER Dirs / Files
	Space-separated names, relative to the repo root, of folders and loose files to install.

.NOTES
	Requires these environment variables (example values), one or both:

		RIMWORLD_DIR_STEAM      = H:\Games\Steam\steamapps\common\RimWorld
		RIMWORLD_DIR_STANDALONE = %USERPROFILE%\RimWorldWin64

	To debug: build the Debug configuration (this script installs the mod), then run RimWorld
	and use Visual Studio's Debug -> Attach to Process with "Managed (.NET Core / .NET 5+)"
	code type.
#>
[CmdletBinding()]
param(
	[string] $ProjectDir,
	[string] $ModName,
	[string] $Configuration = '',
	[string] $Version = '',
	[string] $Dirs = 'About Assemblies Languages Textures v1.7',
	[string] $Files = 'LoadFolders.xml',
	[string] $SevenZip = 'C:\Program Files\7-Zip\7z.exe'
)

$ErrorActionPreference = 'Stop'

function Set-AboutModVersion {
	<#
		Keeps <modVersion> in About.xml in step with the project version.
	#>
	param([string] $Path, [string] $Version)

	if (-not (Test-Path -LiteralPath $Path)) { throw "About.xml not found at $Path" }
	if ($Version -notmatch '^[0-9]+(\.[0-9]+)*(-[A-Za-z0-9.\-]+)?$') {
		throw "Refusing to write '$Version' into About.xml - it does not look like a version."
	}

	$bytes = [IO.File]::ReadAllBytes($Path)
	$text = [IO.File]::ReadAllText($Path)
	$open = '<modVersion>'
	$close = '</modVersion>'

	$openIndex = $text.IndexOf($open)
	if ($openIndex -ge 0) {
		$closeIndex = $text.IndexOf($close, $openIndex)
		if ($closeIndex -lt 0) { throw "About.xml has an unterminated <modVersion> element." }
		$valueStart = $openIndex + $open.Length
		$updated = $text.Substring(0, $valueStart) + $Version + $text.Substring($closeIndex)
	}
	else {
		# First run against a copy that has no <modVersion> yet: add one after <author>.
		$authorIndex = $text.IndexOf('</author>')
		if ($authorIndex -lt 0) { throw "About.xml has neither a <modVersion> nor an </author> element." }
		$newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
		$insertAt = $authorIndex + '</author>'.Length
		$updated = $text.Substring(0, $insertAt) + $newline + "`t$open$Version$close" + $text.Substring($insertAt)
	}

	if ($updated -eq $text) {
		Write-Host "  About.xml: <modVersion> is already $Version"
		return
	}

	$hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
	[IO.File]::WriteAllText($Path, $updated, (New-Object System.Text.UTF8Encoding($hasBom)))
	Write-Host "  About.xml: <modVersion> set to $Version"
}

function Copy-Tree {
	<#
		Merges $Source into $Destination, overwriting files.
	#>
	param([string] $Source, [string] $Destination)

	$root = $Source.TrimEnd('\')
	New-Item -ItemType Directory -Force -Path $Destination | Out-Null

	foreach ($dir in @(Get-ChildItem -LiteralPath $Source -Directory -Recurse)) {
		$rel = $dir.FullName.Substring($root.Length).TrimStart('\')
		New-Item -ItemType Directory -Force -Path (Join-Path $Destination $rel) | Out-Null
	}
	foreach ($file in @(Get-ChildItem -LiteralPath $Source -File -Recurse)) {
		$rel = $file.FullName.Substring($root.Length).TrimStart('\')
		$target = Join-Path $Destination $rel
		New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
		Copy-Item -LiteralPath $file.FullName -Destination $target -Force
	}
}

try {
	$sourceDir = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
	$repoRoot = Split-Path -Parent $sourceDir
	if (-not $ModName) { $ModName = Split-Path -Leaf $repoRoot }

	$dirsToCopy = @($Dirs -split '\s+' | Where-Object { $_ })
	$filesToCopy = @($Files -split '\s+' | Where-Object { $_ })

	# RimWorld always looks for these four at the mod root, so a folder that exists here but is
	# missing from -Dirs would silently never get installed.
	foreach ($standard in 'About', 'Assemblies', 'Languages', 'Textures') {
		if (($dirsToCopy -notcontains $standard) -and (Test-Path -LiteralPath (Join-Path $repoRoot $standard))) {
			Write-Warning "'$standard' exists in the repo but is not in -Dirs, so it will not be installed."
		}
	}

	$what = if ($Configuration) { " ($Configuration)" } else { '' }
	Write-Host "Installing $ModName$what from $repoRoot"

	if ($Version) {
		Set-AboutModVersion -Path (Join-Path $repoRoot 'About\About.xml') -Version $Version
	}
	else {
		Write-Host '  About.xml: no version was passed, leaving <modVersion> untouched'
	}

	# One install per RimWorld root that is actually configured and present.
	$installed = 0
	foreach ($varName in 'RIMWORLD_DIR_STEAM', 'RIMWORLD_DIR_STANDALONE') {
		$gameRoot = [Environment]::GetEnvironmentVariable($varName)
		if (-not $gameRoot -or -not (Test-Path -LiteralPath $gameRoot)) { continue }

		$target = Join-Path (Join-Path $gameRoot 'Mods') $ModName
		Write-Host "  -> $target"
		New-Item -ItemType Directory -Force -Path $target | Out-Null

		foreach ($dir in $dirsToCopy) {
			$from = Join-Path $repoRoot $dir
			if (-not (Test-Path -LiteralPath $from)) {
				Write-Warning "skipping '$dir': not present in the repo"
				continue
			}
			Copy-Tree -Source $from -Destination (Join-Path $target $dir)
		}
		foreach ($file in $filesToCopy) {
			$from = Join-Path $repoRoot $file
			if (-not (Test-Path -LiteralPath $from)) {
				Write-Warning "skipping '$file': not present in the repo"
				continue
			}
			Copy-Item -LiteralPath $from -Destination $target -Force
		}

		if ($varName -eq 'RIMWORLD_DIR_STEAM') {
			if (Test-Path -LiteralPath $SevenZip) {
				$archive = "$target.zip"
				& $SevenZip a $archive $target | Out-Null
				if ($LASTEXITCODE -ne 0) { throw "7-Zip failed with exit code $LASTEXITCODE creating $archive" }
				Write-Host "     zipped -> $archive"
			}
			else {
				Write-Warning "not zipping: 7-Zip not found at '$SevenZip'"
			}
		}

		$installed++
	}

	if ($installed -eq 0) {
		Write-Warning 'nothing was installed: neither RIMWORLD_DIR_STEAM nor RIMWORLD_DIR_STANDALONE points at an existing folder.'
	}
	exit 0
}
catch {
	Write-Host "Install failed: $($_.Exception.Message)"
	exit 1
}
