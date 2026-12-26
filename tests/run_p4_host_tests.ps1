param(
    [switch]$KeepArtifacts,
    [switch]$Qualification,
    [string[]]$Suite = @(),
    [switch]$ListSuites
)

# Keep this file ASCII-only. It has no BOM, and Windows PowerShell 5.1 decodes a
# BOM-less file as ANSI: a non-ASCII byte inside an executable string corrupts
# the parse of everything after it, which surfaces as a cascade of unrelated
# syntax errors hundreds of lines further down.

$ErrorActionPreference = "Stop"
if ($Qualification -and ($Suite.Count -gt 0 -or $ListSuites)) {
    throw "Qualification requires the complete host gate, not selected suites"
}

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Gcc = Get-Command gcc -ErrorAction Stop
$Node = Get-Command node -ErrorAction Stop

# ── What the Assert-File* gates are, and are not ────────────────────────────
#
# These are lint rules over source text, not tests. They cannot observe
# behaviour; they observe spelling. Prefer, in this order:
#
#   1. A behaviour test that executes the path. If one exists, the gate is
#      redundant and should be deleted rather than kept "for safety" — a
#      redundant text rule only adds a way to fail on a rename.
#   2. A compile or link contract in tests/api_contract. That is the right tool
#      for "this symbol must/must not be reachable": the compiler answers the
#      real question and tolerates reformatting.
#   3. A gate here, only when neither is possible: the absence of an *idiom*
#      (atoi, a wildcard CORS header, a #define over an RTOS call), a
#      file-static that no test can link against, or a header the host toolchain
#      cannot parse (LVGL, esp_lcd).
#
# When a gate is the third case, say so at the gate. Patterns must be code
# identifiers, never comment prose: prose breaks on rewording and proves nothing
# about the code.

function Assert-FileDoesNotContain {
    param(
        [string]$Name,
        [string]$Description,
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$LiteralPatterns,
        [Alias("Pattern")][string]$RegexPattern
    )

    if (-not $Name) {
        $Name = $Description
    }
    if (-not $Name) {
        $Name = "file guard"
    }
    if (-not $PSBoundParameters.ContainsKey("LiteralPatterns")) {
        $LiteralPatterns = @()
    }
    if (-not $PSBoundParameters.ContainsKey("RegexPattern")) {
        $RegexPattern = $null
    }

    Write-Host "==> static $Name"
    foreach ($pattern in $LiteralPatterns) {
        $matches = Select-String -LiteralPath $Path -Pattern $pattern -SimpleMatch
        if ($matches) {
            $first = $matches | Select-Object -First 1
            throw "$Name contains forbidden selector pattern '$pattern' at $($first.Path):$($first.LineNumber)"
        }
    }
    if ($RegexPattern) {
        $matches = Select-String -LiteralPath $Path -Pattern $RegexPattern
        if ($matches) {
            $first = $matches | Select-Object -First 1
            throw "$Name contains forbidden pattern '$RegexPattern' at $($first.Path):$($first.LineNumber)"
        }
    }
}

function Assert-FileContains {
    param(
        [string]$Name,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$LiteralPatterns
    )

    if (-not $Name) {
        $Name = "file guard"
    }

    Write-Host "==> static $Name"
    foreach ($pattern in $LiteralPatterns) {
        $matches = Select-String -LiteralPath $Path -Pattern $pattern -SimpleMatch
        if (-not $matches) {
            throw "$Name missing required pattern '$pattern' in $Path"
        }
    }
}

function Assert-FilePatternsOrdered {
    param(
        [string]$Name,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$LiteralPatterns
    )

    Write-Host "==> static $Name"
    $content = Get-Content -LiteralPath $Path -Raw
    $searchFrom = 0
    foreach ($pattern in $LiteralPatterns) {
        $index = $content.IndexOf($pattern, $searchFrom, [System.StringComparison]::Ordinal)
        if ($index -lt 0) {
            throw "$Name missing ordered pattern '$pattern' after offset $searchFrom in $Path"
        }
        $searchFrom = $index + $pattern.Length
    }
}

function Invoke-Step {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][string]$Executable,
        [string[]]$Arguments = @(),
        # When set, the step must print "TESTS_RUN=<n>" with n at least this
        # value. A passing exit code only proves nothing failed - it says nothing
        # about how much ran, so a test function that is deleted or commented out
        # leaves the suite green. Pinning the count is what makes silently lost
        # coverage a failure. Raise the number when coverage is added.
        [int]$MinTestsRun = 0
    )

    Write-Host "==> $Name"
    Push-Location $WorkingDirectory
    # Windows PowerShell 5.1 turns any native-command stderr output into a
    # NativeCommandError record, which $ErrorActionPreference='Stop' then promotes
    # to a terminating error. A single gcc warning would therefore abort the whole
    # suite locally while PowerShell 7 (used by CI) ran it to completion. Exit code
    # is the only success signal that means the same thing on both.
    $previousErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if ($MinTestsRun -gt 0 -or $Qualification) {
            $output = & $Executable @Arguments 2>&1
            $output | ForEach-Object { Write-Host $_ }
        } else {
            & $Executable @Arguments
            $output = @()
        }
        if ($LASTEXITCODE -ne 0) {
            throw "$Name failed with exit code $LASTEXITCODE"
        }
        if ($Qualification -and ($output | Select-String -Pattern '(?i)(^\s*SKIP:|^\s*\(No PDB path|SKIPPING the .*tests)')) {
            throw "$Name skipped a required qualification case"
        }
        if ($MinTestsRun -gt 0) {
            $match = $output | Select-String -Pattern 'TESTS_RUN=(\d+)' | Select-Object -Last 1
            if (-not $match) {
                throw "$Name did not report TESTS_RUN; expected at least $MinTestsRun assertions"
            }
            $ran = [int]$match.Matches[0].Groups[1].Value
            if ($ran -lt $MinTestsRun) {
                throw "$Name ran $ran assertions, expected at least $MinTestsRun - coverage was removed"
            }
            Write-Host "    TESTS_RUN=$ran (floor $MinTestsRun)"
        }
    } finally {
        $ErrorActionPreference = $previousErrorAction
        Pop-Location
    }
}

function Invoke-ApiContract {
    # The compiler is the oracle for the public API surface. The positive file
    # must compile; every file under retired/ must not. Nothing is linked or
    # run: the question is what a caller can still see, not what a binary
    # contains. This replaces Assert-File(DoesNot)Contains on public headers,
    # which matched names in comments, passed a reformatted declaration, and
    # never checked a signature.
    $dir = Join-Path $RepoRoot "tests/api_contract"
    $inc = @(
        "-I../support/stubs",
        "-I../../firmware/p4-core/components/library/include",
        "-I../../firmware/p4-core/components/audio_engine/include",
        "-I../../firmware/p4-core/components/usb_storage/include",
        "-I../../firmware/p4-core/components/wifi_link/include"
    )

    Invoke-Step -Name "static public API contract compiles" `
        -WorkingDirectory $dir `
        -Executable $Gcc.Source `
        -Arguments (@("-fsyntax-only", "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11") + $inc + @("test_api_contract.c"))

    $retired = Get-ChildItem -LiteralPath (Join-Path $dir "retired") -Filter *.c | Sort-Object Name
    if ($retired.Count -eq 0) {
        throw "no retired-API contract files found; the negative half of the API contract is missing"
    }
    $previousErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        foreach ($file in $retired) {
            $symbol = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
            Write-Host "==> static retired API $symbol stays unreachable"
            Push-Location $dir
            try {
                & $Gcc.Source (@("-fsyntax-only", "-Werror=implicit-function-declaration", "-std=c11") + $inc + @($file.FullName)) 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    throw "retired API '$symbol' is reachable again: $($file.Name) still compiles"
                }
                # The failure above is the expected outcome. Clear it so it does
                # not linger as the script's own exit status.
                $global:LASTEXITCODE = 0
            } finally {
                Pop-Location
            }
        }
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
}

function Assert-OverviewInactiveGuardBeforeCacheUpdate {
    $Path = Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c"
    Write-Host "==> static overview inactive tab does not validate waveform cache"
    $text = Get-Content -LiteralPath $Path -Raw
    $start = $text.IndexOf("static void ui_render_overview_main_waveform")
    if ($start -lt 0) {
        throw "ui_render_overview_main_waveform not found"
    }
    $end = $text.IndexOf("#else", $start)
    if ($end -lt 0) {
        throw "ui_render_overview_main_waveform WIN32 split not found"
    }
    $body = $text.Substring($start, $end - $start)
    $guard = $body.IndexOf("s_overview_active_tab != 0")
    $update = $body.IndexOf("ui_overview_wave_cache_update")
    if ($update -lt 0) {
        throw "ui_overview_wave_cache_update not found in ui_render_overview_main_waveform"
    }
    if ($guard -lt 0 -or $guard -gt $update) {
        throw "ui_render_overview_main_waveform can validate waveform cache while overview tab is inactive"
    }
}

# The P4's FPU is single-precision only, so any double that reaches the audio
# hot path is emulated in libgcc - hundreds of cycles per operation on a task
# that must finish every 5.8 ms block. The gate this replaces searched
# audio_keylock.c for a "double <identifier>" declaration, which catches only
# the most explicit way to introduce one. The likelier accidents are implicit:
# a dropped f suffix on a literal, or sqrt() where sqrtf() was meant. Neither
# writes the word "double" anywhere, and both were invisible to the regex.
#
# Let the compiler decide instead. Every one of these files is clean today, so
# the contract costs nothing and covers the whole DSP hot path rather than the
# single file the old gate happened to name.
# The firmware wrappers are policed by name above, because that list is closed.
# The test tree needs the opposite check: not "these four are gone" but "no test
# compiles through another test again". Four had survived the firmware sweep, and
# the damage was not a broken build - the runner compiled test_x_current.c while
# the file named after the suite sat there looking authoritative, so edits to it
# did nothing. A name list would not have caught a fifth under a new name.
function Assert-NoTestSideCompilationWrappers {
    Write-Host "==> static no test compiles through another test"
    $testRoot = Join-Path $RepoRoot "tests"
    foreach ($file in Get-ChildItem -LiteralPath $testRoot -Filter *.c -Recurse) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        if ($text -match '#\s*include\s+"[^"]*test_[^"]*\.c"') {
            throw ("$($file.Name) includes another test source; fold it into the base test instead " +
                   "(see the four retired *_current.c wrappers)")
        }
        if ($text -match '#\s*define\s+main\b') {
            throw "$($file.Name) renames main, which is how the retired wrappers hid a second entry point"
        }
    }
}

function Invoke-SinglePrecisionContract {
    $dir = Join-Path $RepoRoot "firmware/p4-core/components/audio_engine"
    $sources = @(
        "audio_keylock.c", "audio_filter.c", "audio_eq.c", "audio_resampler.c",
        "audio_smart_cfx.c", "audio_delay_fx.c", "audio_flanger_fx.c",
        "audio_pad_fx.c", "audio_mixer.c", "audio_scratch.c", "audio_censor.c"
    )
    foreach ($source in $sources) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir $source))) {
            throw "single-precision contract names $source, which no longer exists"
        }
    }
    Invoke-Step -Name "static audio DSP hot path stays single-precision" `
        -WorkingDirectory $dir `
        -Executable $Gcc.Source `
        -Arguments (@("-fsyntax-only", "-Wdouble-promotion", "-Werror=double-promotion",
                      "-std=c99", "-Iinclude", "-I.") + $sources)
}

# AE_LOCK is one global recursive mutex shared with transport/status and the
# output task's scratch-control path. A USB page fetch taken while holding it
# therefore blocks unrelated real-time/control work for the whole transfer.
# The decode loops warm the pages first and take the lock afterwards. The
# ordering is the entire point, so check the order rather than only presence.
function Assert-DecodeWarmsCacheBeforeEngineLock {
    $Path = Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c"
    Write-Host "==> static decode warms the compressed cache before taking AE_LOCK"
    $lines = Get-Content -LiteralPath $Path
    $audioEngineText = Get-Content -LiteralPath $Path -Raw
    $callSites = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch 'ae_warm_cache_for_next_read\(eng, fw\);') { continue }
        $callSites++
        # The next statement must be the lock; blank lines between are fine.
        $j = $i + 1
        while ($j -lt $lines.Count -and $lines[$j].Trim() -eq "") { $j++ }
        if ($j -ge $lines.Count -or $lines[$j] -notmatch 'AE_LOCK\(\);') {
            throw "audio_engine.c:$($i + 1): cache warming is not immediately followed by AE_LOCK(); the USB read can land back under the lock"
        }
    }
    if ($callSites -ne 2) {
        throw "expected 2 ae_warm_cache_for_next_read call sites in audio_engine.c (sample-rate latch and steady-state decode), found $callSites"
    }
    if ($audioEngineText -notmatch 'AE_WAV_DECODE_READ_BYTES\s+\(MINIMP3_MAX_SAMPLES_PER_FRAME\s*\*\s*4u\)' -or
        $audioEngineText -notmatch 'eng->format\s*!=\s*AUDIO_FORMAT_FLAC' -or
        $audioEngineText -notmatch 'page_count\s*=\s*fw->cache\.page_count' -or
        $audioEngineText -notmatch 'audio_compressed_cache_prefetch_pages\(&fw->cache, start, page_count\)') {
        throw "decode cache warming must cover the exact PCM16 WAV read and the full bounded FLAC window"
    }
}

function Assert-OverviewMainRenderCommitGuard {
    $Path = Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c"
    Write-Host "==> static overview main waveform commits only after successful render"
    $text = Get-Content -LiteralPath $Path -Raw
    $start = $text.IndexOf("static void ui_render_overview_main_waveform")
    if ($start -lt 0) {
        throw "ui_render_overview_main_waveform not found"
    }
    $end = $text.IndexOf("/* Render the overview waveform", $start)
    if ($end -lt 0) {
        throw "ui_render_overview_main_waveform end marker not found"
    }
    $body = $text.Substring($start, $end - $start)
    $commit = $body.IndexOf("panel->last_wave_center_ms = center_ms")
    if ($commit -lt 0) {
        throw "ui_render_overview_main_waveform does not commit last_wave_center_ms"
    }
    $guard = $body.LastIndexOf("if (!main_wave_rendered)", $commit)
    if ($guard -lt 0) {
        throw "ui_render_overview_main_waveform can mark a waveform rendered after a skipped/failed blit"
    }
}

function Assert-OverviewLoadDefersMainWaveRender {
    $Path = Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c"
    Write-Host "==> static overview load defers main waveform render to scheduler"
    $text = Get-Content -LiteralPath $Path -Raw
    $start = $text.IndexOf("void ui_overview_load_waveform_data")
    if ($start -lt 0) {
        throw "ui_overview_load_waveform_data not found"
    }
    $end = $text.IndexOf("void ui_overview_update_cue_markers", $start)
    if ($end -lt 0) {
        throw "ui_overview_load_waveform_data end marker not found"
    }
    $body = $text.Substring($start, $end - $start)
    if ($body.Contains("ui_render_overview_main_waveform")) {
        throw "ui_overview_load_waveform_data direct-renders the main waveform during track load"
    }
    if (-not $body.Contains("ui_overview_arm_all_wave_reblits")) {
        throw "ui_overview_load_waveform_data must re-arm all deck waveform overlays after any track load"
    }
}

function Assert-FatfsBoolDefaults {
    $path = Join-Path $RepoRoot "firmware/p4-core/components/fatfs/Kconfig"
    Write-Host "==> static FatFS bool defaults use Kconfig y/n syntax"
    $text = Get-Content -LiteralPath $path -Raw
    foreach ($symbol in @("FATFS_PRINT_LLI", "FATFS_PRINT_FLOAT")) {
        $blockPattern = "(?ms)^\s*config\s+$symbol\b(?<body>.*?)(?=^\s*(?:config|choice|endmenu|menu)\b|\z)"
        $block = [regex]::Match($text, $blockPattern)
        if (-not $block.Success) {
            throw "$symbol block not found in $path"
        }
        if ($block.Groups["body"].Value -notmatch "(?m)^\s*default\s+n\s*$") {
            throw "$symbol must use 'default n' bool syntax in $path"
        }
    }
}

function Assert-CiDependenciesPinned {
    $path = Join-Path $RepoRoot ".github/workflows/esp-idf-6-migration.yml"
    Write-Host "==> static CI actions and ESP-IDF image use immutable references"
    $lines = Get-Content -LiteralPath $path

    $usesCount = 0
    foreach ($line in $lines) {
        if ($line -notmatch '^\s*uses:\s*(?<action>[^@\s]+)@(?<ref>[^\s#]+)(?<comment>\s+#.*)?$') {
            continue
        }
        $usesCount++
        $actionRef = $Matches["ref"]
        $versionComment = $Matches["comment"]
        if ($actionRef -notmatch '^[0-9a-f]{40}$') {
            throw "mutable action reference in $path`: $line"
        }
        if ($versionComment -notmatch '#\s*v\d') {
            throw "pinned action is missing its readable version comment in $path`: $line"
        }
    }
    if ($usesCount -eq 0) {
        throw "no external action references found in $path"
    }

    $image = $lines | Where-Object {
        $_ -match '^\s*IDF_IMAGE:\s*espressif/idf:v6\.0\.2@sha256:[0-9a-f]{64}\s*$'
    }
    if (@($image).Count -ne 1) {
        throw "IDF_IMAGE must pin the v6.0.2 OCI digest exactly once in $path"
    }
}

function Invoke-SourceContracts {
Invoke-Step -Name "web UI browser contract" `
    -WorkingDirectory (Join-Path $RepoRoot "tests/web_ui_contract") `
    -Executable $Node.Source `
    -Arguments @("test_web_ui_contract.mjs") `
    -MinTestsRun 7

Assert-FileDoesNotContain `
    -Name "audio_engine explicit deck state" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("s_active_eng", "#define s_eng", "select_engine", "restore_engine")

# These file-static helpers had no callers, so a host link contract cannot
# observe them. The firmware build remains the authoritative warning check.
Assert-FileDoesNotContain `
    -Name "project-local ESP-IDF 6 dead diagnostics stay removed" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("static int64_t ae_now_us(", "static void ae_diag_log_memory(")

# A UART warning at 115200 baud is longer than one 256-frame audio period and
# can turn the first timing outlier into a permanent warning/deadline cascade.
# Keep all ESP_LOG formatting outside the ae_output block accounting helper;
# the periodic health monitor owns aggregated service-log reporting.
$audioEnginePath = Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c"
$audioEngineSource = Get-Content -LiteralPath $audioEnginePath -Raw
$outputDiagMatch = [regex]::Match(
    $audioEngineSource,
    '(?s)static void ae_diag_record_output_block\(.*?\r?\n\}\r?\n\r?\nstatic void ae_fail_load')
Write-Host "==> p4 realtime output diagnostics never format ESP logs"
if (-not $outputDiagMatch.Success) {
    throw "could not locate ae_diag_record_output_block for realtime logging gate"
}
if ($outputDiagMatch.Value -match '(?:ESP_(?:EARLY_|DRAM_)?LOG[A-Z_]*|esp_log_writev?)\s*\(') {
    throw "ae_diag_record_output_block performs blocking ESP_LOG formatting"
}
Write-Host "    PASS"

Assert-FileContains `
    -Name "p4 audio output defers position bookkeeping without blocking its deadline" `
    -Path $audioEnginePath `
    -LiteralPatterns @(
        "audio_output_note_bookkeeping(output_position_epochs, consumed);",
        "audio_output_commit_bookkeeping();",
        "if (!AE_TRY_LOCK()) return;"
    )

Assert-FileContains `
    -Name "p4 live seek rearms prebuffer and invalidates stale output progress" `
    -Path $audioEnginePath `
    -LiteralPatterns @(
        "#define AE_SEEK_PREBUFFER_FRAMES  AE_LOOP_TRIM_MIN_RUNWAY_FRAMES",
        "atomic_store_u32(&s_start_prebuffer_frames[deck],",
        "AE_SEEK_PREBUFFER_FRAMES);",
        "atomic_load_u32(&s_start_prebuffer_frames[deck])",
        "!__atomic_exchange_n(&s_start_waiting[deck], true, __ATOMIC_ACQ_REL)",
        "atomic_load_bool(&s_start_seek_pending[deck]) ||",
        "atomic_store_bool(&s_start_seek_pending[ctx->deck], false);",
        "output_position_epoch_bump(deck);"
    )

Assert-FileContains `
    -Name "p4 late-output anomalies are aggregated outside the audio task" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_app/app_main.c") `
    -LiteralPatterns @("health_monitor_cb", "SERVICE_LOG_AUDIO_OUTPUT_LATE", "d.output_late_count - last_late",
        "#define AUDIO_MON_PRIORITY        2u", "xTaskCreatePinnedToCore(health_monitor_task")

Assert-FileContains `
    -Name "p4 media acceptance counters are exposed by status" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        '\"locked_backend_reads1\":%u',
        '\"locked_backend_reads2\":%u',
        '\"bna_recovered\":%u',
        "usb_dwc_compat_bna_recovered_count()"
    )

Assert-FileContains `
    -Name "p4 natural EOF tail is not reported as PCM starvation" `
    -Path $audioEnginePath `
    -LiteralPatterns @(
        "audio_eof_policy_should_count_empty_source(",
        "atomic_load_bool(&s_engines[deck].eof)"
    )

Assert-FileContains `
    -Name "p4 library load worker preserves internal RAM for audio task startup" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @(
        "xTaskCreateWithCaps(ui_track_load_worker",
        "MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT",
        "vTaskDeleteWithCaps(NULL)"
    )

Assert-FatfsBoolDefaults
Assert-CiDependenciesPinned

# The two gates below stay source-level on purpose: both guard firmware-only code
# paths that the host harness cannot execute (per-task TLS, and the audio engine
# behind #ifndef WIN32). They are narrow ownership markers, not behaviour tests.
Assert-FileContains `
    -Name "p4 ANLZ short-read detection is per-task, not a shared global" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_anlz.c") `
    -LiteralPatterns @("ANLZ_PARSE_LOCAL", "static ANLZ_PARSE_LOCAL bool s_anlz_short_read")

Assert-FileContains `
    -Name "p4 discarded track load retires only its own generated audio session" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("audio_session_generation", "ui_library_release_deck_audio_session", "audio_engine_deck_stop_session")

Assert-FileContains `
    -Name "p4 UI load worker always has a fixed completion token" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("ui_track_load_result_t result_storage = {0}", "sizeof(ui_track_load_result_t) <= UI_TRACK_LOAD_STACK / 2u", "xQueueSend(s_track_load_result_q, result, portMAX_DELAY)")

Assert-FileDoesNotContain `
    -Name "p4 UI load completion no longer depends on heap allocation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("heap_caps_calloc(1, sizeof(*result)", "calloc(1, sizeof(*result)", "track load result allocation failed")

Assert-FileContains `
    -Name "p4 deck LOAD lifecycle is serialized and generation-owned" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("lifecycle_begin_load", "lifecycle_advance_generation", "audio_engine_deck_stop_session")

Assert-FileContains `
    -Name "deck core owns coherent loaded-track publication" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("deck_loaded_track_store_publish", "deck_loaded_track_store_acquire", "deck_loaded_track_store_clear_all")

Assert-FileContains `
    -Name "ANLZ readers retain immutable snapshots without cloning" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/anlz_snapshot.c") `
    -LiteralPatterns @("anlz_snapshot_create", "anlz_snapshot_retain", "anlz_snapshot_release", "__atomic_compare_exchange_n")

Assert-FileDoesNotContain `
    -Name "deck ANLZ acquire no longer deep-copies payloads" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_loaded_track_store.c") `
    -LiteralPatterns @("deck_loaded_track_store_clone", "anlz_clone(&store->")

Assert-FileDoesNotContain `
    -Name "UI ANLZ acquire no longer deep-copies payloads" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_deck_anlz_store.c") `
    -LiteralPatterns @("ui_deck_anlz_store_get", "anlz_clone(&store->", "ANLZ_READER_BANKS")

Assert-FileContains `
    -Name "UI frame and Overview retain ANLZ for their complete pointer lifetime" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui.c") `
    -LiteralPatterns @("ctx->deck_anlz[deck] = ui_deck_anlz_acquire(deck)", "ui_release_frame_context(&ctx)")

Assert-FileContains `
    -Name "Overview owns ANLZ across LVGL callbacks" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("s_overview_deck_snapshot[idx] = next", "anlz_snapshot_release(old)")

Assert-FileDoesNotContain `
    -Name "deck core no longer borrows loaded-track fields from UI" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("ui_library_loaded_track_key_for_deck", "ui_get_deck_anlz_metadata", "ui_library_deck_bpm")

Assert-FileDoesNotContain `
    -Name "library cross-task events no longer use lossy volatile flags" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("s_library_needs_refresh", "s_usb_removed_pending")

Assert-FileContains `
    -Name "library refresh and USB removal use durable event generations" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("ui_event_counter_request", "ui_event_counter_sample", "s_library_refresh_applied", "s_usb_removed_applied")

Assert-FileContains `
    -Name "P4 OTA requires signed bundle before flash begin" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "ddj_ota_manifest_parse",
        "ddj_ota_manifest_verify_signature",
        "p4_ota_begin(&manifest)",
        "Invalid OTA manifest signature"
    )

Assert-FileContains `
    -Name "P4 OTA UI selects signed bundle" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web/index.html") `
    -LiteralPatterns @(".ddjota", "signed P4")

Assert-FileContains `
    -Name "P4 Wi-Fi Remote uses the accepted shared service credential" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/include/wifi_link.h") `
    -LiteralPatterns @('WIFI_LINK_PASSWORD    "Pajoniiir"')

Assert-FileContains `
    -Name "P4 SoftAP offers WPA2/WPA3 transition mode with PMF capability" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @(
        "cfg.ap.authmode = WIFI_AUTH_WPA2_WPA3_PSK;",
        "cfg.ap.pmf_cfg.capable = true;",
        "cfg.ap.pmf_cfg.required = false;"
    )

Assert-FileContains `
    -Name "P4 clean configuration enables SoftAP SAE support" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @(
        "CONFIG_WIFI_RMT_ENABLE_WPA3_SAE=y",
        "CONFIG_WIFI_RMT_SOFTAP_SAE_SUPPORT=y"
    )

Assert-FileDoesNotContain `
    -Name "audio_engine per-deck firmware decode PCM buffers" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("static int16_t s_decode_pcm[MINIMP3_MAX_SAMPLES_PER_FRAME * 2];")

Assert-FileDoesNotContain `
    -Name "overview main RGB565 runtime path" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("if (!overlay_rendered)")

Assert-FileDoesNotContain `
    -Name "overview runtime avoids full RGB565 redraw" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("ui_overview_renderer_draw_main_rgb565(overlay")

Assert-NoTestSideCompilationWrappers
Invoke-SinglePrecisionContract
Assert-DecodeWarmsCacheBeforeEngineLock
Assert-OverviewInactiveGuardBeforeCacheUpdate
Assert-OverviewMainRenderCommitGuard
Assert-OverviewLoadDefersMainWaveRender

Assert-FileDoesNotContain `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview_wave_cache.c") `
    -Pattern "memmove\s*\(" `
    -Description "overview waveform cache must not use CPU memmove for steady scroll"

Assert-FileDoesNotContain `
    -Name "overview mini waveform avoids full canvas invalidation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("lv_obj_invalidate(panel->mini_wave_canvas);")

Assert-FileDoesNotContain `
    -Name "overview title avoids continuous LVGL marquee invalidation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("LV_LABEL_LONG_SCROLL_CIRCULAR", "LV_LABEL_LONG_DOT")

Assert-FileDoesNotContain `
    -Name "overview timer avoids frame-rate LVGL text invalidation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("remain_ms / 10u")

Assert-FileContains `
    -Name "P4 Overview shows elapsed + remaining time on the BPM row at BPM font size" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_TIME_X",
        "OVERVIEW_ELAPSED_W",
        "OVERVIEW_REMAIN_X",
        "OVERVIEW_REMAIN_W",
        "_Static_assert(OVERVIEW_REMAIN_X + OVERVIEW_REMAIN_W <= OVERVIEW_BPM_X",
        "panel->label_time_elapsed = ui_overview_value_label(panel->panel, &lv_font_montserrat_24,",
        "ui_overview_format_elapsed_time",
        "ui_overview_format_remaining_time"
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview blue title strip is title-only (no time pill)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_TITLE_TIME_X",
        "OVERVIEW_TITLE_TIME_W"
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview title strip avoids split timer labels" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "label_time_secs",
        "label_time_fraction",
        "OVERVIEW_TITLE_TIMER_MAIN_W",
        "OVERVIEW_TITLE_TIMER_FRACTION_X",
        "OVERVIEW_TITLE_TIMER_FRACTION_W"
    )

Assert-FileContains `
    -Name "P4 Overview beat strip geometry derives from waveform center" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_BEAT_STRIP_CENTER_GAP_PX",
        "OVERVIEW_BEAT_STRIP_STEP_PX",
        "OVERVIEW_WAVE_CENTER_X + ui_overview_beat_strip_offset_x(i)",
        "OVERVIEW_DECK2_WAVE_Y + OVERVIEW_CV_H"
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview beat strip avoids legacy hardcoded dot positions" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "pulse_x = 358",
        "pulse_x = 382",
        "pulse_x = 418",
        "pulse_x = 442",
        "pulse_y = (deck_idx == CTRL_DECK_1) ? 288 : 300"
    )

Assert-FileContains `
    -Name "P4 Overview beat strip uses interpolated deck position" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("ui_update_overview_beat_strip(deck, elapsed_ms)")

Assert-FileDoesNotContain `
    -Name "P4 Overview removes disabled legacy phase meter" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "ui_create_overview_phase_meter",
        "ui_update_phase_meter",
        "s_phase_meter_label"
    ) `
    -RegexPattern '\bOVERVIEW_PHASE_[WXY]\b'

Assert-FileContains `
    -Name "P4 Overview tempo cluster keeps pitch readable" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_PITCH_CHIP_W",
        "lv_font_montserrat_18",
        "lv_obj_set_style_bg_color(panel->label_pitch, COL_PANEL_DK",
        "lv_obj_set_style_border_color(panel->label_pitch, COL_GREEN",
        "pitch_centipct < 0 ? COL_RED : COL_GREEN"
    )

Assert-FileContains `
    -Name "P4 Overview tempo cluster displays decimal effective BPM" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "ui_overview_base_bpm_x100",
        "bpm_centi",
        "%u.%02u"
    )

Assert-FileContains `
    -Name "P4 Overview shows deck-local VU meters beside transport controls" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_TRANSPORT_X",
        "OVERVIEW_TRANSPORT_W",
        "OVERVIEW_VU_X",
        "_Static_assert(OVERVIEW_VU_X >= (OVERVIEW_TRANSPORT_X + OVERVIEW_TRANSPORT_W + 4)",
        "OVERVIEW_VU_H",
        "vu_segment",
        "ui_overview_update_vu_meter",
        "ctx->mixer_snapshot.deck_peak_display[deck]"
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview VU meters avoid transport button overlap" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "#define OVERVIEW_VU_X 67",
        "panel->play_button = ui_overview_compact_button(panel->panel, deck, 4, top_y + 60, 76",
        "ui_overview_compact_button(panel->panel, deck, 4, top_y + 102, 76, `"CUE`""
    )

Assert-FileContains `
    -Name "P4 Overview deck badges stay clear of VU meters" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_DECK_BADGE_W",
        "_Static_assert(OVERVIEW_DECK_BADGE_X + OVERVIEW_DECK_BADGE_W + 4 <= OVERVIEW_VU_X",
        'deck == CTRL_DECK_1 ? "D1" : "D2"'
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview deck badges avoid legacy wide labels" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        '"DECK 1"',
        '"DECK 2"',
        "lv_obj_set_size(panel->label_deck, 76, 38)"
    )

Assert-FileContains `
    -Name "P4 Overview deck badges match play/cue size and Library LOAD fill colours" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "_Static_assert(OVERVIEW_DECK_BADGE_W == OVERVIEW_TRANSPORT_W",
        "_Static_assert(OVERVIEW_DECK_BADGE_H == OVERVIEW_SIDE_BTN_H",
        "lv_color_t bg = (idx == CTRL_DECK_1) ? COL_ACCENT : COL_GREEN;",
        "lv_obj_set_style_text_color(panel->label_deck, COL_ON_ACCENT, LV_PART_MAIN);"
    )

Assert-FileContains `
    -Name "P4 Overview Beat FX uses compact right rail with effect-colour coding" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "OVERVIEW_FX_PANEL_H",
        "OVERVIEW_FX_DEPTH_BAR_H",
        "ui_overview_fx_effect_color",
        "effect_chip",
        "pill_bg",
        "depth_fill"
    )

Assert-FileDoesNotContain `
    -Name "P4 Overview Beat FX avoids deck2 title overlap" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @(
        "lv_obj_set_size(s_overview_fx_panel, fx_w, 316)",
        "s_overview_fx.enabled_bar = ui_overview_bar(s_overview_fx_panel, row_x, 258, row_w, 40"
    )

Assert-FileDoesNotContain `
    -Name "deck_core UI-only buttons use semantic button mapping" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("on_button(DECK_CORE_COMPAT_DECK, (button_id_t)ev.id")

Assert-FileDoesNotContain `
    -Name "audio output pacing includes render time" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("write_elapsed_us")

# ui.c needs LVGL; the screen registry cannot be executed on the host.
Assert-FileDoesNotContain `
    -Name "P4 local UI excludes removed Key Shift screen" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui.c") `
    -LiteralPatterns @('"KEY SHIFT"', "ui_performance_tabs_create_key_shift")

# ui_performance_tabs.c needs LVGL, which the host toolchain does not build.
Assert-FileDoesNotContain `
    -Name "P4 performance tabs exclude removed Key Shift controls" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_performance_tabs.c") `
    -LiteralPatterns @("KEY TRANSPOSE", "NO TRANSPOSITION", "ui_performance_tabs_create_key_shift")

# ui_performance_tabs.h pulls in LVGL, which the host toolchain does not build,
# so this stays a text check rather than a compile contract.
Assert-FileDoesNotContain `
    -Name "P4 performance tabs API excludes removed Key Shift screen" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/include/ui_performance_tabs.h") `
    -LiteralPatterns @("ui_performance_tabs_create_key_shift", "toggle_master_tempo")

# ui.c needs LVGL; see the note above.
Assert-FileDoesNotContain `
    -Name "P4 local UI excludes removed Loop and Beat Jump screens" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui.c") `
    -LiteralPatterns @('"BEAT JUMP"', "UI_TAB_LOOP", "UI_TAB_BEAT_JUMP", "ui_performance_tabs_create_beat_loop", "ui_performance_tabs_create_beat_jump")

# ui_performance_tabs.c needs LVGL; see the note above.
Assert-FileDoesNotContain `
    -Name "P4 performance tabs exclude removed Loop and Beat Jump controls" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_performance_tabs.c") `
    -LiteralPatterns @("ui_performance_tabs_create_beat_loop", "ui_performance_tabs_create_beat_jump", "loop_btn_event_cb", "jump_btn_event_cb", "EXIT LOOP")

Assert-FileDoesNotContain `
    -Name "P4 performance tabs API excludes removed Loop and Beat Jump screens" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/include/ui_performance_tabs.h") `
    -LiteralPatterns @("ui_performance_tabs_create_beat_loop", "ui_performance_tabs_create_beat_jump", "ui_performance_tabs_update_loop_screen_state")

# ui_settings.c needs LVGL.
Assert-FileDoesNotContain `
    -Name "P4 Settings excludes retired monitor speaker switch" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_settings.c") `
    -LiteralPatterns @("MONITOR SPEAKER", "audio_out_event_cb", "monitor_route_label")

Assert-FileDoesNotContain `
    -Name "P4 Settings update avoids removed tab index" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_settings.c") `
    -LiteralPatterns @("active_tab != 6")

Assert-FileContains `
    -Name "P4 Settings wireless switches use dark off-state styling" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_settings.c") `
    -LiteralPatterns @("ui_settings_style_wireless_switch", "LV_PART_INDICATOR", "LV_PART_KNOB", "COL_PANEL_DK", "P4 REMOTE: ")

Assert-FileContains `
    -Name "P4 Settings mixer status strip keeps title clear of controls" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_settings.c") `
    -LiteralPatterns @(
        'ui_settings_section(screen, 30, 356, s_config.hor_res - 60, 64, "MIXER STATUS")',
        "mixer_section, 18, 34, 110, 22",
        "lv_obj_set_size(btn_cue, 142, 22);",
        "lv_obj_set_pos(btn_cue, 570, 34);"
    )

Assert-FileContains `
    -Name "p4 OTA validates chip and project before activation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota/p4_ota.c") `
    -LiteralPatterns @("P4_OTA_PROJECT_NAME", "wrong firmware project", "esp_ota_set_boot_partition")

Assert-FileContains `
    -Name "p4 status API exposes controller and service-log health" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "service_log_get_status",
        "web_api_format_controller_json",
        "web_api_format_service_log_json"
    )

Assert-FileContains `
    -Name "p4 status exposes USB1 probe diagnostics" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        '\"p4_usb\"',
        "usb_host_manager_get_diagnostics",
        "controller_usb_host_get_diagnostics",
        '\"last_probe_stage_name\"',
        '\"last_parent_port\"'
    )

Assert-FileContains `
    -Name "p4 JC4880 Full-Speed connector selects PHY0 without burning eFuse" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_storage_shared.c") `
    -LiteralPatterns @(
        ".override_fs_phy_index = true",
        ".fs_phy_index = board_capabilities_get()->fs_phy_index",
        "do not burn USB_PHY_SEL"
    )

Assert-FileContains `
    -Name "p4 USB host manager applies the requested Full-Speed PHY route" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_host_manager/usb_host_manager.c") `
    -LiteralPatterns @(
        "usb_wrap_ll_phy_select(&USB_WRAP, s_config.fs_phy_index)",
        '"USB Full-Speed root routed to PHY%u"'
    )

Assert-FileContains `
    -Name "p4 USB recovery only succeeds after indexed root power-on completes" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_host_manager/usb_host_manager.c") `
    -LiteralPatterns @(
        "RECOVERY_POWER_ON_TIMEOUT_MS",
        "if (rc == ESP_OK)",
        "if (rc != ESP_ERR_INVALID_STATE)",
        '"USB%u recovery power-on timed out: %s"',
        "return RECOVERY_CYCLE_FAILED;"
    )

Assert-FileContains `
    -Name "p4 USB recovery atomically preserves an active per-root enumeration" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/cmake/apply_espressif_usb_idle_recovery_patch.cmake") `
    -LiteralPatterns @(
        "pajoniiir_hcd_port_power_off_if_disconnected",
        "port->state == HCD_PORT_STATE_DISCONNECTED",
        "port->flags.event_pending",
        "ESP_ERR_NOT_FINISHED",
        "usb_host_lib_power_off_root_port_if_idle_by_index",
        "Could not replace all esp-usb HCD, Hub, and Host Library sources"
    )

Assert-FileContains `
    -Name "p4 USB manager suppresses recovery once attach or enumeration is active" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_host_manager/usb_host_manager.c") `
    -LiteralPatterns @(
        "recovery_power_off_if_idle",
        "RECOVERY_CYCLE_SUPPRESSED_ACTIVE",
        '"USB%u recovery suppressed: attach/enumeration is active"',
        "s_recovery_suppressed_active"
    )

Assert-FileContains `
    -Name "p4 USB recovery resumes a prior half-completed power cycle" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_host_manager/usb_host_manager.c") `
    -LiteralPatterns @(
        "const bool powered_off_now = rc == ESP_OK",
        "rc != ESP_OK && rc != ESP_ERR_INVALID_STATE",
        '"USB%u recovery resumes from already-off root"',
        "usb_host_manager_set_root_power_by_index(port, true)"
    )

Assert-FileContains `
    -Name "p4 status exposes USB root recovery outcomes" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        '\"recovery_coalesced\"',
        "host_diag.recovery_successes",
        "host_diag.recovery_suppressed_active",
        "host_diag.recovery_failures",
        "host_diag.recovery_queue_drops"
    )

# CMake source replacement cannot execute in the host harness, so pin both the
# fail-closed integration hook and the accepted HS/FS FIFO values textually.
Assert-FileContains `
    -Name "p4 dual USB build applies a fail-closed per-controller FIFO layout" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/CMakeLists.txt") `
    -LiteralPatterns @(
        "apply_espressif_usb_fifo_patch.cmake",
        "apply_espressif_usb_idle_recovery_patch.cmake"
    )

Assert-FileContains `
    -Name "p4 dual USB FIFO patch preserves bulk HS and periodic OUT FS capacity" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/cmake/apply_espressif_usb_fifo_patch.cmake") `
    -LiteralPatterns @(
        "idf_component_get_property(_pajoniiir_usb_dir usb COMPONENT_DIR)",
        "port->fifo_config.nptx_fifo_lines = 256;",
        "port->fifo_config.ptx_fifo_lines = 128;",
        "port->fifo_config.nptx_fifo_lines = 20;",
        "port->fifo_config.ptx_fifo_lines = 100;",
        "_pajoniiir_upstream_at EQUAL -1",
        "Could not replace esp-usb hcd_dwc.c"
    )

Assert-FileContains `
    -Name "p4 pins the esp-usb disconnect/recycle race fix" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/idf_component.yml") `
    -LiteralPatterns @(
        'version: "cc65dc268f9fb6e89b8b3c6c9e94f5aa1dbb2ccb"'
    )

Assert-FileContains `
    -Name "p4 dual-USB defaults keep a bounded flash coredump" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @(
        "CONFIG_ESP_COREDUMP_ENABLE_TO_FLASH=y",
        "CONFIG_ESP_COREDUMP_MAX_TASKS_NUM=8",
        "CONFIG_ESP_COREDUMP_LOGS=n"
    )

Assert-FileContains `
    -Name "p4 status exposes a safe crash summary without raw coredump bytes" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "esp_core_dump_image_check",
        "esp_core_dump_get_summary",
        "esp_core_dump_get_panic_reason",
        "crash_dump_work_t *work = NULL",
        "char *crash_dump_json = calloc",
        '\"crash_dump\"',
        '\"panic_reason\"',
        '\"mcause\"'
    )

Assert-FileContains `
    -Name "p4 manager activates the matched profile locally" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/controller_profile_manager/controller_profile_manager.c") `
    -LiteralPatterns @("cpm_read_profile", "controller_profile_runtime_activate", "cpm_activate_bound_profile")

Assert-FileContains `
    -Name "p4 controller events and LED output stay local" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_local_controller/p4_local_controller.c") `
    -LiteralPatterns @("control_link_inject_semantic", "control_link_set_led_sink", "controller_led_runtime_send")

Assert-FileContains `
    -Name "p4 controller USB client remains scheduler-unpinned" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_local_controller/p4_local_controller.c") `
    -LiteralPatterns @(".task_core_id = tskNO_AFFINITY")

Assert-FileDoesNotContain `
    -Name "p4 controller USB client excludes the experimental CPU0 pin" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_local_controller/p4_local_controller.c") `
    -LiteralPatterns @("LOCAL_CONTROLLER_USB_TASK_CORE")

# The USB client consumes the UAC ring and ae_output is its sole producer.
# Keep them at equal priority so dense MIDI traffic cannot starve the producer;
# ae_output's blocking I2S write and explicit yield points still service USB.
Assert-FileContains `
    -Name "p4 UAC consumer and audio producer share a scheduler priority" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/controller_usb_host/controller_usb_host.c") `
    -LiteralPatterns @("#define CONTROLLER_USB_ACTIVE_PRIORITY 6u")

Assert-FileContains `
    -Name "p4 audio output priority contract remains explicit" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @(
        "#define AE_OUTPUT_TASK_PRIORITY 6u",
        "AE_OUTPUT_TASK_PRIORITY"
    )

Assert-FileContains `
    -Name "p4 active control-link component compiles only the local adapter" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/control_link/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "control_link_local.c" "flx4_led_snapshot.c"')

Assert-FileDoesNotContain `
    -Name "p4 active control-link component excludes legacy UART and bulk transport" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/control_link/CMakeLists.txt") `
    -LiteralPatterns @("control_link_uart.c", "ctrl_bulk.c", "cp_xfer.c", "control_link_rx_stats.c")

Assert-FileDoesNotContain `
    -Name "p4 active application has no monitor PCM component dependency" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/main/CMakeLists.txt") `
    -LiteralPatterns @("monitor_pcm_link")

Assert-FileContains `
    -Name "OTA release packager emits only P4 silicon for all three board projects" `
    -Path (Join-Path $RepoRoot "tools/package_ota_release.ps1") `
    -LiteralPatterns @('[ValidateSet("main-deck-p4", "main-deck-jc1060", "main-deck-m3")]', '"--target", "p4"', 'target = "p4"')

Assert-FileDoesNotContain `
    -Name "OTA release packager excludes the retired S3 target" `
    -Path (Join-Path $RepoRoot "tools/package_ota_release.ps1") `
    -LiteralPatterns @("firmware/control-board-s3", "control-board-s3", '"--target", "s3"')

Assert-FileContains `
    -Name "p4 status API exposes bounded UAC ring health" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "audio_uac_ring_low_alarm_frames",
        "audio_uac_ring_high_alarm_frames",
        "audio_uac_ring_state_name",
        '\"ring_low_alarm_frames\":%u',
        '\"ring_high_alarm_frames\":%u',
        '\"ring_state\":\"%s\"',
        '\"data_loss\":%s',
        '\"data_loss_flags\":%u',
        "usb_headphone_active_data_loss_flags"
    )

Assert-FileContains `
    -Name "authenticated web controls wake without consuming the mutation" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "deck_core_queue_remote_event",
        "web_wait_for_play_state",
        '"409 Conflict"',
        '"Play state unchanged"'
    )

Assert-FileContains `
    -Name "p4 audio_engine exposes a per-deck platter-hold mute (vinyl phase 1)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("s_deck_hold", "audio_engine_deck_set_hold", "if (atomic_load_bool(&s_deck_hold[deck])) return false;")

Assert-FileContains `
    -Name "p4 deck_core enters platter-hold on jog touch and scrubs while touched" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("case CTRL_DECK_CTL_JOG_TOUCH:", "handle_jog_touch", "audio_engine_deck_set_hold(deck, true)", "s_jog_touched[deck]")

Assert-FileContains `
    -Name "p4 audio_engine exposes canonical PCM timeline to scratch without a second PCM copy" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_scratch_buffer.h", "init_scratch_buffers", "sync_scratch_view_from_timeline", "scratch begin D%u unavailable: canonical timeline not allocated -> platter hold")

# File-static storage plus retired calls; see the ANLZ note above.
Assert-FileDoesNotContain `
    -Name "p4 legacy independent scratch PCM store stays retired" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("s_scratch_storage", "audio_scratch_buffer_push(scratch", "audio_scratch_buffer_mark_newest_ms(scratch")

Assert-FileContains `
    -Name "p4 audio_scratch DSP engine renders bidirectional interpolated scratch (vinyl phase 3)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_scratch.c") `
    -LiteralPatterns @("audio_scratch_render", "audio_scratch_buffer_read_frame_back", "head_back -= s->velocity", "past_new_edge", "past_old_edge")

Assert-FileContains `
    -Name "p4 audio_engine routes a scratching deck to the scratch engine (vinyl phase 4)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("ae_scratch_render_cb", "audio_engine_deck_scratch_begin", "audio_engine_deck_scratch_move", "audio_engine_deck_scratch_end", ".scratch_active = atomic_load_bool(&s_scratch_playing")

Assert-FileContains `
    -Name "p4 audio_engine cross-fades the scratch->forward release handoff (vinyl phase 4b)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("AE_SCRATCH_HANDOFF_FADE_OUT", "AE_SCRATCH_HANDOFF_FADE_IN", "AE_SCRATCH_HANDOFF_RING", "AE_SCRATCH_XFADE_STEP")

Assert-FileContains `
    -Name "p4 scratch handoff is output-owned and preserves the 64-bit timeline epoch" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("static uint64_t          s_scratch_origin_play_seq", "scratch_handoff_publish_command", "scratch_handoff_apply_pending_command")

Assert-FileContains `
    -Name "p4 MAIN I2S writes are bounded and STOP wakes the channel" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_output_sink_write_all", "audio_output_mark_sink_fault", "bsp_audio_main_i2s_abort_write")

Assert-FileDoesNotContain `
    -Name "p4 MAIN I2S output never uses an unbounded driver wait" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("i2s_channel_write(s_main_i2s_tx, frames, bytes, &written, portMAX_DELAY)")

Assert-FileContains `
    -Name "p4 FLAC cache faults trigger decoder replacement instead of EOF" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_fw_preload_stream_fault_epoch", "flac_recovery_pending", "ae_flac_recover_decoder")

Assert-FileContains `
    -Name "p4 deck_core gates jog touch to scratch behind CONFIG_AUDIO_SCRATCH_ENABLED (vinyl phase 4)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("#if CONFIG_AUDIO_SCRATCH_ENABLED", "audio_engine_deck_scratch_begin(deck)", "audio_engine_deck_scratch_move(deck, delta)", "audio_engine_deck_scratch_end(deck)")

Assert-FileContains `
    -Name "p4 mixer supports an optional scratch frame source (vinyl phase 4)" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_output_mixer.c") `
    -LiteralPatterns @("deck->scratch_active && deck->scratch_render", "deck->scratch_render(deck->scratch_ctx")

Assert-FileContains `
    -Name "p4 ships with vinyl scratch enabled" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @("CONFIG_AUDIO_SCRATCH_ENABLED=y")

# The decoder runs ~2 s ahead of playback, so a loop wrap must withdraw whatever
# it already published past the out point. Without the trim the loop's first
# pass plays that lead - about four beats, off the grid at most tempos.
Assert-FileContains `
    -Name "p4 loop wrap withdraws decoded frames published past the loop out point" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("deck_pcm_drop_newest", "publish_frames", "uint64_t published = eng->frames_since_seek", "AE_LOOP_TRIM_MIN_RUNWAY_FRAMES")

# The one rule that must not rot: the service-network passphrase is never
# returned over the network, and never reaches a query string where it would
# be logged. Status reports only whether one is stored.
Assert-FileContains `
    -Name "p4 OTA config status reports only whether a password is stored" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @('app_settings_ota_get_config(&config)', 'const bool has_password = config.password[0]', 'memset(config.password, 0', '\"has_password\":%s')

# Absence of a field in a hand-formatted JSON string; no symbol involved.
Assert-FileDoesNotContain `
    -Name "p4 web server never serialises the OTA passphrase" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("app_settings_ota_copy_password")

Assert-FileContains `
    -Name "p4 settings log the transactional OTA passphrase snapshot's presence, never its value" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/app_settings/app_settings.c") `
    -LiteralPatterns @('next_pass[0] ? "set" : "none"')

# An AP-to-STA switch must stop the AP service without tearing down the C6
# link; if these are ever folded back into one all-or-nothing teardown the
# transition silently becomes a full radio restart.
Assert-FileContains `
    -Name "p4 Wi-Fi teardown keeps the AP service and the C6 transport separable" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("static void stop_ap_services(void)", "static void stop_wifi_stack(void)", "static void stop_ap_netif(void)")

Assert-FileDoesNotContain `
    -Name "p4 Wi-Fi OFF keeps the one-per-boot ESP-Hosted transport alive" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("esp_hosted_deinit();")

Assert-FileContains `
    -Name "p4 app version excludes derived tags and enforces the descriptor limit" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/cmake/project_version.cmake") `
    -LiteralPatterns @(
        'describe --tags --dirty --exclude "*-g*"',
        "PAJONIIIR_PROJECT_VER_BYTES GREATER 31",
        "ESP-IDF app descriptors allow at most 31 bytes")

Assert-FileDoesNotContain `
    -Name "p4 app version cannot fall back to an unordered commit hash" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/cmake/project_version.cmake") `
    -RegexPattern '\bdescribe\b[^\r\n]*--always(?:\s|$)'

Assert-FileContains `
    -Name "p4 Wi-Fi start retries are bounded" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("wifi_link_retry_note_failure(&retry)", "giving up, radio stays off")

Assert-FileContains `
    -Name "p4 STA association retries are bounded and diagnostic" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @(
        "wifi_link_retry_note_failure(&join_retry)",
        "wifi_link_retry_exhausted(&join_retry)",
        "s_sta_disconnect_reason = event ? event->reason : 0u",
        "timeout_ticks - elapsed"
    )

# Every exit from the STA visit must end back on the AP; the AP is the only way
# the deck is reachable at all, so a path that leaves it down is unrecoverable
# without a wired flash.
Assert-FileContains `
    -Name "p4 STA visit keeps the C6 transport and always has a way back" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("wifi_link_restore_ap", "STA_BIT_GOT_IP", "xEventGroupWaitBits")

# Full operator OFF releases Hosted on boards that share the controller.
# Scope this guard to the temporary service visit and its return path.
Write-Host "==> static p4 STA visit does not tear down ESP-Hosted"
$wifiSource = Get-Content (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") -Raw
$visitStart = $wifiSource.IndexOf('esp_err_t wifi_link_switch_to_sta(')
$visitEnd = $wifiSource.IndexOf('bool wifi_link_is_sta(', $visitStart)
if ($visitStart -lt 0 -or $visitEnd -le $visitStart) { throw 'Missing STA visit boundaries' }
$visitBody = $wifiSource.Substring($visitStart, $visitEnd - $visitStart)
foreach ($teardown in @('stop_hosted_transport()', 'esp_hosted_deinit()', 'bsp_wifi_release_hosted()')) {
    if ($visitBody.Contains($teardown)) { throw "STA visit can call $teardown" }
}

# Pull OTA must gain no authority from having arrived over TLS: the same signed
# manifest, verified by the same code, before anything reaches flash.
Assert-FileContains `
    -Name "p4 pull OTA verifies the bundle signature before writing flash" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @("ddj_ota_manifest_verify_signature(header, sizeof(header))", "rc = p4_ota_begin(&manifest);")

Assert-FilePatternsOrdered `
    -Name "p4 pull OTA binds the signed version before opening the OTA partition" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @("p4_ota_pull_validate_bundle_release", "p4_ota_begin(&manifest)")

Assert-FileContains `
    -Name "p4 pull OTA reports the failing download or flash stage" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @(
        'stage = "read signed header"',
        'stage = "stop audio"',
        'stage = "begin flash"',
        'stage = "download image"',
        'stage = "finalize image"',
        'failure_stage, esp_err_to_name(rc)'
    )

Assert-FileContains `
    -Name "p4 pull OTA web status preserves the concrete ESP-IDF error" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_app/app_main.c") `
    -LiteralPatterns @(
        "chk.state == P4_OTA_PULL_FAILED",
        "p4_ota_pull_format_failure_detail",
        "esp_err_to_name(chk.last_error)"
    )

Assert-FileContains `
    -Name "p4 pull OTA retries transport idle without accepting EOF" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @(
        "HTTP_IDLE_RETRY_MAX 3u",
        "got != -ESP_ERR_HTTP_EAGAIN",
        "http_fetch_headers_with_idle_retry(client)",
        "len == -(int64_t)ESP_ERR_HTTP_EAGAIN ? ESP_ERR_TIMEOUT",
        "http_read_with_idle_retry(client, (char *)header + have",
        'p4_ota_abort(stalled ? "download stalled" : "download truncated")'
    )

Assert-FileContains `
    -Name "p4 pull OTA preserves connection-open transport errors" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @(
        "esp_http_client_open(client, 0)",
        "http_transport_error(client, rc)"
    )

Assert-FileContains `
    -Name "pull OTA publisher derives channel version from a verified signed bundle" `
    -Path (Join-Path $RepoRoot "tools/publish_ota_release.ps1") `
    -LiteralPatterns @("verify-bundle", '$metadata["version"]')

Assert-FileContains `
    -Name "p4 pull OTA installs only a release a check offered and the caller names back" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @("s_status.state != P4_OTA_PULL_AVAILABLE", "strcmp(expected_release, s_status.available_release)")

# The recorder is off by default: its write latency is dominated by the microSD
# card rather than by the firmware, and chasing that cost a great deal of bench
# time for something off the critical path. These guards keep it that way, and
# keep the audio hot path from paying for a feature that is not built.
Assert-FileContains `
    -Name "p4 gates the recorder master tap behind CONFIG_AUDIO_RECORDER_ENABLED" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("#if !defined(AUDIO_ENGINE_PC_TEST) && CONFIG_AUDIO_RECORDER_ENABLED")

Assert-FileContains `
    -Name "p4 gates the recording endpoints behind CONFIG_AUDIO_RECORDER_ENABLED" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("#if CONFIG_AUDIO_RECORDER_ENABLED")

# sdkconfig content; a build-configuration property, not a code one.
Assert-FileDoesNotContain `
    -Name "p4 ships with the microSD recorder disabled" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @("CONFIG_AUDIO_RECORDER_ENABLED=y")

Assert-FileContains `
    -Name "p4 audio_engine tears down scratch playback on reload/stop and when a deck stops mid-scratch" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("clear_scratch_playback_state", "atomic_load_bool(&s_scratch_playing[d]) && !deck_output_active(d)")

Assert-FileContains `
    -Name "p4 audio_engine permits loaded cue scratch and no-ops an unmatched release" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("if (!eng->loaded || eng->sample_rate == 0u || eng->loading)", "s_scratch_started_paused", "if (!atomic_load_bool(&s_scratch_playing[deck])) {")

Assert-FileContains `
    -Name "p4 audio_engine publishes the scratch handoff phase with release/acquire" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("scratch_handoff_store", "scratch_handoff_load", "__ATOMIC_ACQUIRE", "__ATOMIC_RELEASE")

Assert-FileContains `
    -Name "p4 scratch begin supports a fast re-grab during release handoff" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("scratch_handoff_publish_command(deck, AE_SCRATCH_COMMAND_REGRAB)", "scratch_handoff_apply_pending_command(d)")

Assert-FileContains `
    -Name "p4 UI position follows the audible scratch head" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("scratch_head_snapshot(deck)", "audio_scratch_track_position_ms", "scratch_position_authoritative ? 0.0f")

Assert-FileContains `
    -Name "p4 waveform disables forward interpolation for scratch-authoritative position" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_overview.c") `
    -LiteralPatterns @("scratch_position_authoritative", "? 0u", "mixer_snapshot.scratch_position_authoritative")

Assert-FileContains `
    -Name "p4 paused seek pre-roll centers cue scratch history and future" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_cue_preroll_arm(", "publish_cue_preroll(", "timeline_preroll_generation", "audio_pcm_timeline_set_playhead")

Assert-FileContains `
    -Name "p4 scratch position and release wrap inside active loops" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_scratch_track_position_ms", "eng->loop_active", "s_engines[deck].loop_start_ms", "s_engines[deck].loop_end_ms")

Assert-FileContains `
    -Name "p4 pitch changes are deferred until scratch fade-out reaches silence" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("s_pending_pitch_factor_bits", "s_pending_pitch_valid", "apply_pending_pitch(deck)", "atomic_load_bool(&s_scratch_playing[deck])")

Assert-FileContains `
    -Name "p4 pitch and jog state use atomic float bits across control and output tasks" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @(
        "pitch_factor_bits",
        "s_jog_bend_bits",
        "__atomic_compare_exchange_n(&s_jog_bend_bits[deck]",
        "engine_pitch_load(deck)"
    )

Assert-FileContains `
    -Name "p4 canonical PCM timeline drives decode, output and frame-accurate scratch release" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("AE_TIMELINE_FORWARD_MS", "deck_pcm_push", "pop_deck_source", "sync_scratch_view_from_timeline", "audio_pcm_timeline_set_playhead_frames_back")

# This path depends on the ESP-IDF scheduler and timer, so the real acceptance
# is the instrumented P4 run. These source guards only prevent a release build
# from silently enabling or bypassing the dedicated qualification switch.
$timelineKconfigPath = Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/Kconfig"
$timelineKconfig = Get-Content -LiteralPath $timelineKconfigPath -Raw
$timelineOption = [regex]::Match(
    $timelineKconfig,
    '(?ms)^\s*config\s+AUDIO_PCM_TIMELINE_SCHEDULER_PROBE\b(?<body>.*?)(?=^\s*(?:config|choice|endmenu|menu)\b|\z)')
Write-Host "==> static PCM timeline scheduler probe remains opt-in"
if (-not $timelineOption.Success -or
    $timelineOption.Groups["body"].Value -notmatch '(?m)^\s*default\s+n\s*$') {
    throw "AUDIO_PCM_TIMELINE_SCHEDULER_PROBE must exist and default to n"
}
if (Select-String -LiteralPath (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
        -Pattern "CONFIG_AUDIO_PCM_TIMELINE_SCHEDULER_PROBE=y" -SimpleMatch) {
    throw "production sdkconfig.defaults must not enable PCM timeline scheduler probe"
}
Write-Host "    PASS"

Assert-FileContains `
    -Name "p4 PCM timeline scheduler probe uses an isolated timeline and bounded repetitions" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_pcm_timeline.c") `
    -LiteralPatterns @(
        "TIMELINE_QUALIFICATION_ITERATIONS 100u",
        "s_qualification_timeline",
        "qualification_after_publish",
        "s_publish_max_us >= 10u",
        "SERVICE_LOG_TIMELINE_SCHEDULER_PROBE"
    )

Assert-FilePatternsOrdered `
    -Name "p4 PCM timeline scheduler handoff occurs after the cursor critical section" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_pcm_timeline.c") `
    -LiteralPatterns @(
        "static void cursor_store_absolute",
        "CURSOR_PUBLISH_ENTER();",
        "__atomic_add_fetch(version, 1u",
        "__atomic_add_fetch(version, 1u",
        "CURSOR_PUBLISH_EXIT();",
        "qualification_after_publish(version);"
    )

Assert-FilePatternsOrdered `
    -Name "p4 starts the opt-in PCM timeline scheduler probe after audio initialization" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_app/app_main.c") `
    -LiteralPatterns @("audio_engine_init()", "audio_pcm_timeline_start_scheduler_probe();")

Assert-FileContains `
    -Name "p4 decoder EOF drains pending PCM before natural transport completion" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @(
        "complete_eof_drain_if_ready",
        "audio_eof_policy_should_finish",
        "playback_finished",
        "Decoder EOF is not transport EOF"
    )

Assert-FileDoesNotContain `
    -Name "p4 transport flags use atomic access across decode output and control tasks" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -RegexPattern "eng->(playing|paused|eof|playback_finished)\s*="

Assert-FileContains `
    -Name "p4 continuous audio output periodically gives IDLE0 a watchdog tick" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("audio_output_should_force_idle", "vTaskDelay(pdMS_TO_TICKS(1))", "IDLE0 one real tick")

Assert-FileContains `
    -Name "p4 scratch freeze promptly releases an in-flight canonical timeline writer" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("capture_interrupted", "scratch_writer_needs_cpu")

# The DWC channel-interrupt decoder must stay wrapped. The HAL asserts that every
# channel error also raised CHHLTD, its own header documents BNAINTR as the
# exception, and BNAINTR is in the error mask - so a BNA panics at HAL assertion
# level 2. It is reached on this board, and the mitigation that used to avoid it
# (preloading each track into PSRAM so playback never touched USB) was replaced by
# the bounded cache, which streams from USB continuously. Dropping the wrap again
# would reintroduce a reboot mid-set.
Assert-FileContains `
    -Name "p4 USB storage wraps the DWC channel interrupt decoder" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/CMakeLists.txt") `
    -LiteralPatterns @("usb_dwc_hal_compat.c", "--wrap=usb_dwc_hal_chan_decode_intr")

$dwcShim = Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_dwc_hal_compat.c"
if (-not (Test-Path -LiteralPath $dwcShim)) {
    throw "USB DWC channel decoder wrapper is missing: $dwcShim"
}

# The wrapper mirrors an upstream function, so it has to fail the build on an
# ESP-IDF it was not checked against rather than drift silently.
Assert-FileContains `
    -Name "p4 DWC decoder wrapper is pinned to the ESP-IDF it mirrors" `
    -Path $dwcShim `
    -LiteralPatterns @("ESP_IDF_VERSION_MAJOR != 6", "ESP_IDF_VERSION_MINOR != 0", "#error")

# Only BNA is excused. Any other error without CHHLTD still aborts.
Assert-FileContains `
    -Name "p4 DWC decoder still aborts on a non-BNA missing halt" `
    -Path $dwcShim `
    -LiteralPatterns @("if (!halted && !bna) {", "abort();")

# Absence of a struct *field*, not a function: nothing a caller could reference,
# so there is no compile contract to write. Text check is the only option.
Assert-FileContains `
    -Name "p4 estimated seek moves the bounded-cache cursor without linear scanning" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("eng->file_pos = target_byte", "Estimate seek %u ms")

Assert-FileContains `
    -Name "p4 deck_core quantize binary-searches the beatgrid" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("uint16_t mid = (uint16_t)(lo + (hi - lo) / 2u);", "meta->beats[mid].time_ms < position_ms")

Assert-FileContains `
    -Name "p4 pdb row-slot iterator validates the whole group before subtraction" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_pdb.c") `
    -LiteralPatterns @(
        "if (ptr > p->data_len || ptr < pb || ptr - pb < group_bytes) break;",
        "if (slot < pb || slot + 2u > p->data_len) continue;",
        "ptr -= group_bytes;"
    )

Assert-FileContains `
    -Name "p4 pdb backend reads are bounded and stop after media removal" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_pdb.c") `
    -LiteralPatterns @(
        "len > 8192u ? 8192u : len",
        "media_io_gate_is_available()",
        "pdb_read_at(p->source",
        "p->read_failed = true"
    )

Assert-FileContains `
    -Name "p4 web library stream aborts when the client disconnects" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("send_rc = httpd_resp_send_chunk(req, chunk, chunk_len);", "if (send_rc != ESP_OK) {")

Assert-FileContains `
    -Name "p4 web mutations require allow-listed-host marked POST requests and report queue pressure" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "api_request_allowed(req, true)",
        "web_api_host_allowed(host, ap_ipv4)",
        '"X-DDJ-Control"',
        "queue_rc = deck_core_queue_remote_event(&ev);",
        '"503 Service Unavailable"',
        '.method = HTTP_POST'
    )

Assert-FileContains `
    -Name "p4 Library-load validation gate is guarded, bounded and requires USB0 absent" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "api_library_validation_gate_arm_handler",
        "api_request_allowed(req, true)",
        "usb_storage_is_mounted()",
        "library_validation_gate_arm(60000u)",
        '"/api/validation/library-load-gate/arm"'
    )

Assert-FileContains `
    -Name "p4 audio-load validation gate is guarded, bounded and requires USB0 present" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "api_audio_load_validation_gate_arm_handler",
        "api_request_allowed(req, true)",
        "!usb_storage_is_mounted()",
        "audio_load_validation_gate_arm(deck, 60000u)",
        '"/api/validation/audio-load-gate/arm"'
    )

Assert-FileContains `
    -Name "p4 software-reboot validation endpoint is guarded and requires idle dual USB" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "api_validation_reboot_handler",
        "api_request_allowed(req, true)",
        "req->content_len != 0",
        "ota.state != P4_OTA_IDLE",
        "!usb_storage_is_mounted()",
        "!controller_usb_host_is_connected()",
        "!audio.streaming",
        "deck1.state == AE_LOADING",
        '"/api/validation/reboot"'
    )

Assert-FileContains `
    -Name "p4 delayed reboot task is pinned to core zero for ESP32-P4 cache reset" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "#define DELAYED_RESTART_STACK_BYTES 4096u",
        "#define DELAYED_RESTART_CORE 0",
        'xTaskCreatePinnedToCore(delayed_restart_task, "ota_reboot",',
        'xTaskCreatePinnedToCore(delayed_restart_task, "validation_reboot",',
        "DELAYED_RESTART_CORE)"
    )

Assert-FileContains `
    -Name "p4 pull OTA install and restart task is pinned to core zero" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @(
        'xTaskCreatePinnedToCore(install_task, "ota_install", 10240, offer, 4,',
        "NULL, 0)"
    )

Assert-FileContains `
    -Name "p4 DSP applies control-task FX commands on output block boundaries" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @(
        "audio_output_apply_pending_fx_commands();",
        "publish_echo_command(deck, &config)",
        "publish_flanger_command(deck, &config)",
        "pack_pad_fx_command(config)"
    )

# Idiom in a response header string. web_server.c has no host coverage.
Assert-FileDoesNotContain `
    -Name "p4 web server does not expose wildcard CORS" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("Access-Control-Allow-Origin")

# Idiom: atoi has no failure signal, so its absence is the check. There is
# no symbol to link against and web_server.c has no host coverage.
Assert-FileDoesNotContain `
    -Name "p4 web mutations do not use permissive atoi parsing" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("atoi(")

}

$djlinkSources = @(Get-ChildItem (Join-Path $RepoRoot 'firmware/common/djlink/src') -Filter *.c |
    Sort-Object Name | ForEach-Object { $_.FullName })
$tests = @(
    @{
        Name = 'deck_net_sync'
        Dir = 'tests/deck_net_sync'
        Target = 'test_deck_net_sync.exe'
        Args = @('-Wall','-Wextra','-Werror','-std=c11','-DANLZ_STANDALONE_TEST',
            '-I../../firmware/p4-core/components/deck_core/include',
            '-I../../firmware/p4-core/components/library/include',
            '-o','test_deck_net_sync.exe','test_deck_net_sync.c',
            '../../firmware/p4-core/components/deck_core/deck_net_sync.c','-lm')
    }
    @{
        Name = 'djlink_sync'
        Dir = 'tests/djlink'
        Target = 'test_sync.exe'
        Args = @('-Wall','-Wextra','-Werror','-std=c11','-DANLZ_STANDALONE_TEST',
            '-I../../firmware/common/djlink/include','-I../../firmware/common/dj_link_core/include',
            '-I../../firmware/p4-core/components/deck_core/include',
            '-I../../firmware/p4-core/components/library/include',
            '-o','test_sync.exe','test_sync.c',
            '../../firmware/common/dj_link_core/dj_link_sync.c',
            '../../firmware/common/dj_link_core/dj_link_discovery.c') + $djlinkSources + @('-lm')
    }
    foreach ($assetSuite in @('test_pdb', 'test_link_anlz')) {
        @{
            Name = "djlink_$assetSuite"
            Dir = 'tests/djlink'
            Target = "$assetSuite.exe"
            Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
                '-DANLZ_STANDALONE_TEST', '-DREKORDBOX_PDB_STANDALONE_TEST',
                '-I../../firmware/common/dj_link_core/include',
                '-I../../firmware/p4-core/components/library/include',
                '-o', "$assetSuite.exe", "$assetSuite.c",
                '../../firmware/common/dj_link_core/dj_link_pdb.c',
                '../../firmware/common/dj_link_core/dj_link_anlz.c',
                '../../firmware/p4-core/components/library/rekordbox_pdb.c',
                '../../firmware/p4-core/components/library/rekordbox_anlz.c')
        }
    }
    @{
        Name = 'djlink_cache'
        Dir = 'tests/djlink'
        Target = 'test_cache.exe'
        Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
            '-I../../firmware/common/dj_link_core/include',
            '-I../../firmware/p4-core/components/media_identity/include',
            '-o', 'test_cache.exe', 'test_cache.c',
            '../../firmware/common/dj_link_core/dj_link_cache.c',
            '../../firmware/p4-core/components/media_identity/media_identity.c')
    }
    @{
        Name = 'djlink_browse'
        Dir = 'tests/djlink'
        Target = 'test_browse.exe'
        Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
            '-I../../firmware/common/djlink/include', '-I../../firmware/common/dj_link_core/include',
            '-o', 'test_browse.exe', 'test_browse.c',
            '../../firmware/common/dj_link_core/dj_link_browse.c',
            '../../firmware/common/dj_link_core/dj_link_db.c',
            '../../firmware/common/dj_link_core/dj_link_discovery.c') + $djlinkSources + @('-lm')
    }
    @{
        Name = 'djlink_db_client'
        Dir = 'tests/djlink'
        Target = 'test_db_client.exe'
        Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
            '-I../../firmware/common/djlink/include',
            '-I../../firmware/common/dj_link_core/include', '-o', 'test_db_client.exe',
            'test_db_client.c', '../../firmware/common/dj_link_core/dj_link_db.c') + $djlinkSources + @('-lm')
    }
    @{
        Name = 'djlink_discovery'
        Dir = 'tests/djlink'
        Target = 'test_discovery.exe'
        Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
            '-I../../firmware/common/djlink/include',
            '-I../../firmware/common/dj_link_core/include', '-o', 'test_discovery.exe',
            'test_discovery.c', '../../firmware/common/dj_link_core/dj_link_discovery.c') + $djlinkSources + @('-lm')
    }
    foreach ($codecSuite in @('djlink_test', 'djlink_test2', 'test_db_bounds')) {
        @{
            Name = $codecSuite
            Dir = 'tests/djlink'
            Target = "$codecSuite.exe"
            Args = @('-Wall', '-Wextra', '-Werror', '-std=c11',
                '-I../../firmware/common/djlink/include', '-o', "$codecSuite.exe",
                "$codecSuite.c") + $djlinkSources + @('-lm')
        }
    }
    @{
        Name = "deck_load_lock"
        Dir = "tests/deck_load_lock"
        Target = "test_deck_load_lock.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-o", "test_deck_load_lock.exe", "test_deck_load_lock.c",
            "../../firmware/p4-core/components/deck_core/deck_load_lock.c"
        )
    },
    @{
        Name = "audio_loop_resize"
        Dir = "tests/audio_loop_resize"
        Target = "test_audio_loop_resize.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_loop_resize.exe", "test_audio_loop_resize.c",
            "../../firmware/p4-core/components/audio_engine/audio_loop_resize.c"
        )
    },
    @{
        Name = "audio_loop_prefix"
        Dir = "tests/audio_loop_prefix"
        Target = "test_audio_loop_prefix.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_loop_prefix.exe", "test_audio_loop_prefix.c",
            "../../firmware/p4-core/components/audio_engine/audio_loop_prefix.c",
            "../../firmware/p4-core/components/audio_engine/audio_loop_resize.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_timeline.c"
        )
    },
    @{
        Name = "audio_seek_skip"
        Dir = "tests/audio_seek_skip"
        Target = "test_audio_seek_skip.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_seek_skip.exe", "test_audio_seek_skip.c",
            "../../firmware/p4-core/components/audio_engine/audio_seek_skip.c"
        )
    },
    @{
        Name = "audio_track_length"
        Dir = "tests/audio_track_length"
        Target = "test_audio_track_length.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_track_length.exe", "test_audio_track_length.c",
            "../../firmware/p4-core/components/audio_engine/audio_track_length.c",
            "../../firmware/p4-core/components/audio_engine/audio_seek_skip.c"
        )
    },
    @{
        Name = "audio_cue_preroll"
        Dir = "tests/audio_cue_preroll"
        Target = "test_audio_cue_preroll.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_cue_preroll.exe", "test_audio_cue_preroll.c",
            "../../firmware/p4-core/components/audio_engine/audio_cue_preroll.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_timeline.c"
        )
    },
    @{
        Name = "audio_pvbr_validation"
        Dir = "tests/audio_pvbr_validation"
        Target = "test_audio_pvbr_validation.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_pvbr_validation.exe", "test_audio_pvbr_validation.c"
        )
    },
    @{
        Name = "ui_beat_indicator"
        Dir = "tests/ui_beat_indicator"
        Target = "test_ui_beat_indicator.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_ui_beat_indicator.exe", "test_ui_beat_indicator.c",
            "../../firmware/p4-core/components/ui/ui_beat_indicator.c"
        )
    },
    @{
        Name = "audio_load_validation_gate"
        Dir = "tests/audio_load_validation_gate"
        Target = "test_audio_load_validation_gate.exe"
        Args = @(
            "-O1", "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-DAUDIO_LOAD_VALIDATION_GATE_HOST_TEST",
            "-DMEDIA_IO_GATE_STANDALONE_TEST",
            "-I../support/rtos", "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-o", "test_audio_load_validation_gate.exe",
            "test_audio_load_validation_gate.c",
            "../support/rtos/fake_rtos.c",
            "../../firmware/p4-core/components/audio_engine/audio_load_validation_gate.c",
            "../../firmware/p4-core/components/media_io_gate/media_io_gate.c"
        )
    },
    @{
        Name = "library_validation_gate"
        Dir = "tests/library_validation_gate"
        Target = "test_library_validation_gate.exe"
        Args = @(
            "-O1", "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-DLIBRARY_VALIDATION_GATE_HOST_TEST",
            "-DMEDIA_IO_GATE_STANDALONE_TEST",
            "-I../support/rtos", "-I../support/stubs",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-o", "test_library_validation_gate.exe",
            "test_library_validation_gate.c",
            "../support/rtos/fake_rtos.c",
            "../../firmware/p4-core/components/library/library_validation_gate.c",
            "../../firmware/p4-core/components/media_io_gate/media_io_gate.c"
        )
    },
    @{
        Name = "ui_load_gate"
        MinTestsRun = 12
        Dir = "tests/ui_load_gate"
        Target = "test_ui_load_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_load_gate.exe",
            "test_ui_load_gate.c",
            "../../firmware/p4-core/components/ui/ui_load_gate.c"
        )
    },
    @{
        Name = "ui_track_duration"
        Dir = "tests/ui_track_duration"
        Target = "test_ui_track_duration.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_track_duration.exe", "test_ui_track_duration.c"
        )
    },
    @{
        Name = "audio_eof_policy"
        Dir = "tests/audio_eof_policy"
        Target = "test_audio_eof_policy.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_eof_policy.exe",
            "test_audio_eof_policy.c",
            "../../firmware/p4-core/components/audio_engine/audio_eof_policy.c"
        )
    },
    @{
        Name = "audio_start_gate"
        Dir = "tests/audio_start_gate"
        Target = "test_audio_start_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_start_gate.exe",
            "test_audio_start_gate.c",
            "../../firmware/p4-core/components/audio_engine/audio_start_gate.c"
        )
    },
    @{
        Name = "audio_output_bookkeeping"
        Dir = "tests/audio_output_bookkeeping"
        Target = "test_audio_output_bookkeeping.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_output_bookkeeping.exe",
            "test_audio_output_bookkeeping.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_bookkeeping.c"
        )
    },
    @{
        Name = "audio_keylock"
        Dir = "tests/audio_keylock"
        Target = "test_audio_keylock.exe"
        Args = @(
            "-DAUDIO_ANTIALIAS_CACHE=0",
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_keylock.exe",
            "test_audio_keylock.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "-lm"
        )
    },
    @{
        Name = "audio_keylock_m3"
        Dir = "tests/audio_keylock"
        Target = "test_audio_keylock_m3.exe"
        Args = @("-O2", "-Wall", "-Wextra", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_keylock_m3.exe", "test_audio_keylock_m3.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c", "-lm")
    },
    @{
        Name = "audio_dsp_jc_memory"
        Dir = "tests/audio_keylock"
        Target = "test_jc_dsp_memory.exe"
        Args = @("-O2", "-Wall", "-Wextra", "-Werror", "-std=c11", "-DAUDIO_ANTIALIAS_CACHE=0",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_jc_dsp_memory.exe", "test_jc_dsp_memory.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "../../firmware/p4-core/components/audio_engine/audio_resampler.c", "-lm")
    },
    @{
        Name = "audio_resampler_antialias"
        Dir = "tests/audio_resampler"
        Target = "test_antialias.exe"
        Args = @("-O2", "-Wall", "-Wextra", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_antialias.exe", "test_antialias.c",
            "../../firmware/p4-core/components/audio_engine/audio_resampler.c", "-lm")
    },
    @{
        Name = "bsp_scanout"
        Dir = "tests/bsp_scanout"
        Target = "test_bsp_scanout.exe"
        Args = @("-O2", "-Wall", "-Wextra", "-Werror", "-std=c99",
            "-I../../firmware/boards/m3/bsp_p4_m3/include",
            "-I../../firmware/p4-core/components/board_adapter/include",
            "-o", "test_bsp_scanout.exe", "test_bsp_scanout.c")
    },
    @{
        Name = "audio_keylock_search"
        Dir = "tests/audio_keylock"
        Target = "test_audio_keylock_search.exe"
        Args = @(
            "-O2", "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_keylock_search.exe",
            "test_audio_keylock_search.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "-lm"
        )
    },
    @{
        Name = "audio_keylock_tempo"
        Dir = "tests/audio_keylock"
        Target = "test_audio_keylock_tempo.exe"
        Args = @(
            "-O2", "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_keylock_tempo.exe",
            "test_audio_keylock_tempo.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_timeline.c",
            "-lm"
        )
    },
    @{
        Name = "audio_keylock_soak"
        Dir = "tests/audio_keylock_soak"
        Target = "test_audio_keylock_soak.exe"
        RunArgs = @("5")
        Args = @(
            "-O2", "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_keylock_soak.exe",
            "test_audio_keylock_soak.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "-lm"
        )
    },
    @{
        Name = "audio_diag"
        Dir = "tests/audio_diag"
        Target = "test_audio_diag.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_diag.exe",
            "test_audio_diag.c",
            "../../firmware/p4-core/components/audio_engine/audio_diag.c"
        )
    },
    @{
        Name = "audio_mixer"
        Dir = "tests/audio_mixer"
        Target = "test_audio_mixer.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_mixer.exe",
            "test_audio_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_mixer.c"
        )
    },
    @{
        Name = "audio_format"
        Dir = "tests/audio_format"
        Target = "test_audio_format.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_format.exe",
            "test_audio_format.c",
            "../../firmware/p4-core/components/audio_engine/audio_format.c"
        )
    },
    @{
        Name = "audio_decim2"
        Dir = "tests/audio_decim2"
        Target = "test_audio_decim2.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99", "-O2",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/audio_engine",
            "-o", "test_audio_decim2.exe",
            "test_audio_decim2.c",
            "../../firmware/p4-core/components/audio_engine/audio_decim2.c",
            "-lm"
        )
    },
    @{
        Name = "audio_pcm_file"
        Dir = "tests/audio_pcm_file"
        Target = "test_audio_pcm_file.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_pcm_file.exe",
            "test_audio_pcm_file.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_file.c",
            "-lm"
        )
    },
    @{
        Name = "audio_recorder_wav"
        Dir = "tests/audio_recorder_wav"
        Target = "test_audio_recorder_wav.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-o", "test_audio_recorder_wav.exe",
            "test_audio_recorder_wav.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_wav.c"
        )
    },
    @{
        Name = "audio_recorder_pipeline"
        Dir = "tests/audio_recorder_pipeline"
        Target = "test_audio_recorder_pipeline.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-o", "test_audio_recorder_pipeline.exe",
            "test_audio_recorder_pipeline.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_ring.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_writer.c"
        )
    },
    @{
        Name = "audio_recorder_stop_gate"
        MinTestsRun = 17
        Dir = "tests/audio_recorder_stop_gate"
        Target = "test_audio_recorder_stop_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99", "-pthread",
            "-DAUDIO_RECORDER_STOP_GATE_HOST_TEST",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-o", "test_audio_recorder_stop_gate.exe",
            "test_audio_recorder_stop_gate.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_stop_gate.c"
        )
    },
    @{
        Name = "audio_recorder_finalize"
        MinTestsRun = 15
        Dir = "tests/audio_recorder_finalize"
        Target = "test_audio_recorder_finalize.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-o", "test_audio_recorder_finalize.exe",
            "test_audio_recorder_finalize.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_finalize.c"
        )
    },
    @{
        Name = "audio_recorder_sink"
        Dir = "tests/audio_recorder_sink"
        Target = "test_audio_recorder_sink.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-D_POSIX_C_SOURCE=200809L", "-DSD_IO_GATE_STANDALONE_TEST",
            "-Istubs", "-I../support/stubs", "-I../../firmware/p4-core/components/audio_recorder",
            "-I../../firmware/p4-core/components/audio_recorder/include", "-I../../firmware/p4-core/components/sd_io_gate/include",
            "test_audio_recorder_sink.c", "../../firmware/p4-core/components/audio_recorder/audio_recorder_wav.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_finalize.c",
            "../../firmware/p4-core/components/sd_io_gate/sd_io_gate.c", "-o", "test_audio_recorder_sink.exe"
        )
    },
    @{
        Name = "jc8012_ppa_rotation"
        Dir = "tests/sd_cold_power"
        Target = "test_ppa_rotation.exe"
        Args = @("-std=c11", "-Wall", "-Wextra", "-Werror", "test_ppa_rotation.c", "-o", "test_ppa_rotation.exe")
    },
    @{
        Name = "sd_cold_power"
        Dir = "tests/sd_cold_power"
        Target = "test_sd_cold_power.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-I../support/stubs",
            "-I../../firmware/boards/jc-common", "test_sd_cold_power.c",
            "../../firmware/boards/jc-common/sd_cold_power.c", "-o", "test_sd_cold_power.exe"
        )
    },
    @{
        Name = "sd_dma"
        Dir = "tests/sd_dma"
        Target = "test_sd_dma.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-Istubs", "-I../support/stubs",
            "-I../../firmware/p4-core/components/board_adapter/include",
            "-I../../firmware/p4-core/components/sd_idle_wait/include",
            "test_sd_dma.c", "../../firmware/p4-core/components/board_adapter/board_sd_dma.c",
            "../../firmware/p4-core/components/sd_idle_wait/sd_transfer_stats.c",
            "-o", "test_sd_dma.exe"
        )
    },
    @{
        Name = "sd_idle_wrapper_on"
        Dir = "tests/sd_idle_wait"
        Target = "test_sd_idle_wrapper_on.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-DCONFIG_PAJONIIIR_SD_IDLE_WAIT=1",
            "-Istubs", "-I../support/stubs", "-I../../firmware/p4-core/components/sd_idle_wait/include",
            "test_sd_idle_wrapper.c", "../../firmware/p4-core/components/sd_idle_wait/sd_idle_wait.c",
            "../../firmware/p4-core/components/sd_idle_wait/sd_idle_wait_core.c", "-o", "test_sd_idle_wrapper_on.exe"
        )
    },
    @{
        Name = "sd_idle_wrapper_off"
        Dir = "tests/sd_idle_wait"
        Target = "test_sd_idle_wrapper_off.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-DCONFIG_PAJONIIIR_SD_IDLE_WAIT=0",
            "-Istubs", "-I../support/stubs", "-I../../firmware/p4-core/components/sd_idle_wait/include",
            "test_sd_idle_wrapper.c", "../../firmware/p4-core/components/sd_idle_wait/sd_idle_wait.c",
            "../../firmware/p4-core/components/sd_idle_wait/sd_idle_wait_core.c", "-o", "test_sd_idle_wrapper_off.exe"
        )
    },
    @{
        Name = "sd_idle_wait"
        Dir = "tests/sd_idle_wait"
        Target = "test_sd_idle_wait.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror",
            "-I../support/stubs", "-I../../firmware/p4-core/components/sd_idle_wait/include",
            "test_sd_idle_wait.c", "../../firmware/p4-core/components/sd_idle_wait/sd_idle_wait_core.c",
            "-o", "test_sd_idle_wait.exe"
        )
    },
    @{
        Name = "audio_recorder_runtime"
        Dir = "tests/audio_recorder_runtime"
        Target = "test_audio_recorder_runtime.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-DSD_IO_GATE_STANDALONE_TEST",
            "-Istubs", "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_recorder",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-I../../firmware/p4-core/components/sd_io_gate/include",
            "test_audio_recorder_runtime.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_ring.c",
            "../../firmware/p4-core/components/audio_recorder/audio_recorder_stop_gate.c",
            "../../firmware/p4-core/components/sd_io_gate/sd_io_gate.c",
            "-o", "test_audio_recorder_runtime.exe"
        )
    },
    @{
        Name = "sd_io_gate"
        Dir = "tests/sd_io_gate"
        Target = "test_sd_io_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99", "-pthread",
            "-DSD_IO_GATE_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/sd_io_gate/include",
            "-o", "test_sd_io_gate.exe",
            "test_sd_io_gate.c",
            "../../firmware/p4-core/components/sd_io_gate/sd_io_gate.c"
        )
    },
    @{
        Name = "service_log"
        Dir = "tests/service_log"
        Target = "test_service_log.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/service_log/include",
            "-o", "test_service_log.exe",
            "test_service_log.c",
            "../../firmware/p4-core/components/service_log/service_log_format.c"
        )
    },
    @{
        Name = "media_io_gate_concurrent"
        Dir = "tests/media_io_gate"
        Target = "test_concurrent_gate.exe"
        Args = @(
            "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-Wall", "-Wextra", "-Werror", "-pthread",
            "-DMEDIA_IO_GATE_STANDALONE_TEST", "-I../../firmware/p4-core/components/media_io_gate/include",
            "test_concurrent_gate.c", "../../firmware/p4-core/components/media_io_gate/media_io_gate.c",
            "-o", "test_concurrent_gate.exe"
        )
    },
    @{
        Name = "audio_wav_decoder"
        Dir = "tests/audio_wav_decoder"
        Target = "test_audio_wav_decoder.exe"
        Cleanup = @("test_stereo.wav", "test_mono.wav", "test_24bit.wav", "test_pcm.aiff")
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DAUDIO_DECODER_PC_TEST", "-DMEDIA_IO_GATE_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-o", "test_audio_wav_decoder.exe",
            "test_audio_wav_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_file.c",
            "../../firmware/p4-core/components/audio_engine/audio_format.c",
            "../../firmware/p4-core/components/audio_engine/audio_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_wav_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_flac_decoder.c",
            "../../firmware/p4-core/components/media_io_gate/media_io_gate.c", "-lm"
        )
    },
    @{
        Name = "audio_engine"
        Dir = "tests/audio_engine"
        Target = "test_audio_engine.exe"
        Args = @(
            "-Wall", "-Wextra", "-std=c99",
            "-pthread",
            "-DAUDIO_ENGINE_PC_TEST", "-DAUDIO_DECODER_PC_TEST", "-DMEDIA_IO_GATE_STANDALONE_TEST", "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/audio_engine",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-I../support/stubs",
            "-o", "test_audio_engine.exe",
            "test_audio_engine.c",
            "../../firmware/p4-core/components/audio_engine/audio_engine.c",
            "../../firmware/p4-core/components/audio_engine/audio_track_length.c",
            "../../firmware/p4-core/components/audio_engine/audio_loop_prefix.c",
            "../../firmware/p4-core/components/audio_engine/audio_seek_skip.c",
            "../../firmware/p4-core/components/audio_engine/audio_eof_policy.c",
            "../../firmware/p4-core/components/audio_engine/audio_format.c",
            "../../firmware/p4-core/components/audio_engine/audio_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_wav_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_flac_decoder.c",
            "../../firmware/p4-core/components/audio_engine/audio_decim2.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_file.c",
            "../../firmware/p4-core/components/audio_engine/audio_diag.c",
            "../../firmware/p4-core/components/audio_engine/audio_keylock.c",
            "../../firmware/p4-core/components/audio_engine/audio_censor.c",
            "../../firmware/p4-core/components/audio_engine/audio_eq.c",
            "../../firmware/p4-core/components/audio_engine/audio_filter.c",
            "../../firmware/p4-core/components/audio_engine/audio_smart_cfx.c",
            "../../firmware/p4-core/components/audio_engine/audio_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_ring.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_timeline.c",
            "../../firmware/p4-core/components/audio_engine/audio_scratch_buffer.c",
            "../../firmware/p4-core/components/audio_engine/audio_scratch.c",
            "../../firmware/p4-core/components/audio_engine/audio_resampler.c",
            "../../firmware/p4-core/components/audio_engine/audio_delay_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_flanger_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_pad_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_sink.c",
            "../../firmware/p4-core/components/audio_engine/audio_compressed_cache.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_preload.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_runtime.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_task_context.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_task_plan.c",
            "../../firmware/p4-core/components/media_io_gate/media_io_gate.c",
            "-lm"
        )
    },
    @{
        Name = "audio_eq"
        Dir = "tests/audio_eq"
        Target = "test_audio_eq.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_eq.exe",
            "test_audio_eq.c",
            "../../firmware/p4-core/components/audio_engine/audio_eq.c",
            "-lm"
        )
    },
    @{
        Name = "audio_filter"
        MinTestsRun = 36
        Dir = "tests/audio_filter"
        Target = "test_audio_filter.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_filter.exe",
            "test_audio_filter.c",
            "../../firmware/p4-core/components/audio_engine/audio_filter.c",
            "-lm"
        )
    },
    @{
        Name = "audio_smart_cfx"
        Dir = "tests/audio_smart_cfx"
        Target = "test_audio_smart_cfx.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_smart_cfx.exe",
            "test_audio_smart_cfx.c",
            "../../firmware/p4-core/components/audio_engine/audio_smart_cfx.c"
        )
    },
    @{
        Name = "audio_fw_task_plan"
        Dir = "tests/audio_fw_task_plan"
        Target = "test_audio_fw_task_plan.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_fw_task_plan.exe",
            "test_audio_fw_task_plan.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_task_plan.c"
        )
    },
    @{
        Name = "audio_fw_runtime"
        Dir = "tests/audio_fw_runtime"
        Target = "test_audio_fw_runtime.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_fw_runtime.exe",
            "test_audio_fw_runtime.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_runtime.c"
        )
    },
    @{
        Name = "usb_storage_session"
        MinTestsRun = 73
        Dir = "tests/usb_storage_session"
        Target = "test_usb_storage_session.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/usb_storage/include",
            "-o", "test_usb_storage_session.exe",
            "test_usb_storage_session.c",
            "../../firmware/p4-core/components/usb_storage/usb_storage_session.c"
        )
    },
    @{
        Name = "usb_storage_recovery"
        MinTestsRun = 88
        Dir = "tests/usb_storage_recovery"
        Target = "test_usb_storage_recovery.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/usb_storage/include",
            "-o", "test_usb_storage_recovery.exe",
            "test_usb_storage_recovery.c",
            "../../firmware/p4-core/components/usb_storage/usb_storage_recovery.c"
        )
    },
    @{
        Name = "usb_media_partition"
        Dir = "tests/usb_media_partition"
        Target = "test_usb_media_partition.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/usb_storage/include",
            "-o", "test_usb_media_partition.exe",
            "test_usb_media_partition.c",
            "../../firmware/p4-core/components/usb_storage/usb_media_partition.c"
        )
    },
    @{
        Name = "audio_compressed_cache"
        MinTestsRun = 68
        Dir = "tests/audio_compressed_cache"
        Target = "test_audio_compressed_cache.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_compressed_cache.exe",
            "test_audio_compressed_cache.c",
            "../../firmware/p4-core/components/audio_engine/audio_compressed_cache.c"
        )
    },
    @{
        Name = "audio_fw_preload"
        Dir = "tests/audio_fw_preload"
        Target = "test_audio_fw_preload.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_fw_preload.exe",
            "test_audio_fw_preload.c",
            "../../firmware/p4-core/components/audio_engine/audio_compressed_cache.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_preload.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_runtime.c"
        )
    },
    @{
        Name = "audio_fw_task_context"
        Dir = "tests/audio_fw_task_context"
        Target = "test_audio_fw_task_context.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_fw_task_context.exe",
            "test_audio_fw_task_context.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_task_context.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_runtime.c",
            "../../firmware/p4-core/components/audio_engine/audio_fw_task_plan.c"
        )
    },
    @{
        Name = "audio_delay_fx"
        Dir = "tests/audio_delay_fx"
        Target = "test_audio_delay_fx.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_delay_fx.exe",
            "test_audio_delay_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_delay_fx.c"
        )
    },
    @{
        Name = "audio_flanger_fx"
        Dir = "tests/audio_flanger_fx"
        Target = "test_audio_flanger_fx.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_flanger_fx.exe",
            "test_audio_flanger_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_flanger_fx.c",
            "-lm"
        )
    },
    @{
        Name = "audio_scratch_buffer"
        Dir = "tests/audio_scratch_buffer"
        Target = "test_audio_scratch_buffer.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_scratch_buffer.exe",
            "test_audio_scratch_buffer.c",
            "../../firmware/p4-core/components/audio_engine/audio_scratch_buffer.c",
            "-lm"
        )
    },
    @{
        Name = "audio_scratch"
        Dir = "tests/audio_scratch"
        Target = "test_audio_scratch.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_scratch.exe",
            "test_audio_scratch.c",
            "../../firmware/p4-core/components/audio_engine/audio_scratch.c",
            "../../firmware/p4-core/components/audio_engine/audio_scratch_buffer.c",
            "-lm"
        )
    },
    @{
        Name = "audio_censor"
        Dir = "tests/audio_censor"
        Target = "test_audio_censor.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_censor.exe",
            "test_audio_censor.c",
            "../../firmware/p4-core/components/audio_engine/audio_censor.c",
            "-lm"
        )
    },
    @{
        Name = "audio_pad_fx"
        Dir = "tests/audio_pad_fx"
        Target = "test_audio_pad_fx.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_pad_fx.exe",
            "test_audio_pad_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_pad_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_filter.c",
            "../../firmware/p4-core/components/audio_engine/audio_delay_fx.c",
            "-lm"
        )
    },
    @{
        Name = "audio_resampler"
        Dir = "tests/audio_resampler"
        Target = "test_audio_resampler.exe"
        Args = @(
            "-DAUDIO_ANTIALIAS_CACHE=0",
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_resampler.exe",
            "test_audio_resampler.c",
            "../../firmware/p4-core/components/audio_engine/audio_resampler.c",
            "-lm"
        )
    },
    @{
        Name = "audio_output_mixer"
        Dir = "tests/audio_output_mixer"
        Target = "test_audio_output_mixer.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_output_mixer.exe",
            "test_audio_output_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_eq.c",
            "../../firmware/p4-core/components/audio_engine/audio_filter.c",
            "../../firmware/p4-core/components/audio_engine/audio_delay_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_flanger_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_pad_fx.c",
            "../../firmware/p4-core/components/audio_engine/audio_mixer.c",
            "../../firmware/p4-core/components/audio_engine/audio_resampler.c",
            "-lm"
        )
    },
    @{
        Name = "audio_output_sink"
        Dir = "tests/audio_output_sink"
        Target = "test_audio_output_sink.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_output_sink.exe",
            "test_audio_output_sink.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_sink.c"
        )
    },
    @{
        Name = "audio_output_timing"
        Dir = "tests/audio_output_timing"
        Target = "test_audio_output_timing.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_output_timing.exe",
            "test_audio_output_timing.c",
            "../../firmware/p4-core/components/audio_engine/audio_output_timing.c"
        )
    },
    @{
        Name = "audio_wdt_trace"
        Dir = "tests/audio_wdt_trace"
        Target = "test_audio_wdt_trace.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_wdt_trace.exe",
            "test_audio_wdt_trace.c",
            "../../firmware/p4-core/components/audio_engine/audio_wdt_trace.c"
        )
    },
    @{
        Name = "library_load_trace"
        Dir = "tests/library_load_trace"
        Target = "test_library_load_trace.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c11",
            "-DLIBRARY_LOAD_TRACE_HOST_TEST",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_library_load_trace.exe",
            "test_library_load_trace.c",
            "../../firmware/p4-core/components/library/library_load_trace.c"
        )
    },
    @{
        Name = "audio_uac_health"
        Dir = "tests/audio_uac_health"
        Target = "test_audio_uac_health.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_uac_health.exe",
            "test_audio_uac_health.c",
            "../../firmware/p4-core/components/audio_engine/audio_uac_health.c"
        )
    },
    @{
        Name = "controller_usb_audio_stream"
        Dir = "tests/controller_usb_audio"
        Target = "test_controller_usb_audio_stream.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11", "-O2",
            "-DCONFIG_PAJONIIIR_BOARD_JC4880=1",
            "-Istubs",
            "-I../../firmware/p4-core/components/controller_usb_audio",
            "-I../../firmware/p4-core/components/controller_usb_audio/include",
            "-I../../firmware/p4-core/components/service_log/include",
            "-o", "test_controller_usb_audio_stream.exe",
            "test_controller_usb_audio_stream.c",
            "../../firmware/p4-core/components/controller_usb_audio/controller_uac2.c",
            "../../firmware/p4-core/components/controller_usb_audio/controller_audio_ring.c",
            "../../firmware/p4-core/components/controller_usb_audio/controller_audio_resampler.c",
            "../../firmware/p4-core/components/controller_usb_audio/flx4_uac_packetizer.c",
            "../../firmware/p4-core/components/controller_usb_audio/flx4_uac_descriptors.c"
        )
    },
    @{
        Name = "controller_audio_resampler"
        Dir = "tests/controller_audio_resampler"
        Target = "test_controller_audio_resampler.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/controller_usb_audio/include",
            "-o", "test_controller_audio_resampler.exe",
            "test_controller_audio_resampler.c",
            "../../firmware/p4-core/components/controller_usb_audio/controller_audio_resampler.c"
        )
    },
    @{
        Name = "beat_jump"
        Dir = "tests/beat_jump"
        Target = "test_beat_jump.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/beat_jump/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_beat_jump.exe",
            "test_beat_jump.c",
            "../../firmware/p4-core/components/beat_jump/beat_jump.c"
        )
    },
    @{
        Name = "deck_loaded_track_store"
        MinTestsRun = 103
        Dir = "tests/deck_loaded_track_store"
        Target = "test_deck_loaded_track_store.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11", "-pthread",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/library/include",
            "-I../support/stubs",
            "-o", "test_deck_loaded_track_store.exe",
            "test_deck_loaded_track_store.c",
            "anlz_clone_stub.c",
            "../../firmware/p4-core/components/library/anlz_snapshot.c",
            "../../firmware/p4-core/components/deck_core/deck_loaded_track_store.c"
        )
    },
    @{
        Name = "media_identity"
        Dir = "tests/media_identity"
        Target = "test_media_identity.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-o", "test_media_identity.exe",
            "test_media_identity.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c"
        )
    },
    @{
        Name = "ui_deck_anlz_store"
        Dir = "tests/ui_deck_anlz_store"
        Target = "test_ui_deck_anlz_store.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_ui_deck_anlz_store.exe",
            "test_ui_deck_anlz_store.c",
            "anlz_free_stub.c",
            "../../firmware/p4-core/components/library/anlz_snapshot.c",
            "../../firmware/p4-core/components/ui/ui_deck_anlz_store.c"
        )
    },
    @{
        Name = "ui_event_counter"
        MinTestsRun = 124
        Dir = "tests/ui_event_counter"
        Target = "test_ui_event_counter.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_event_counter.exe",
            "test_ui_event_counter.c",
            "../../firmware/p4-core/components/ui/ui_event_counter.c"
        )
    },
    @{
        Name = "hot_cue_store"
        Dir = "tests/hot_cue_store"
        Target = "test_hot_cue_store.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-DHOT_CUE_STORE_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/hot_cue_store/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-o", "test_hot_cue_store.exe",
            "test_hot_cue_store.c",
            "../../firmware/p4-core/components/hot_cue_store/hot_cue_store.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c"
        )
    },
    @{
        Name = "hot_cue_store_nvs"
        Dir = "tests/hot_cue_store_nvs"
        Target = "test_hot_cue_store_nvs.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            # Shared no-op logging/check macros omit the firmware TAG reference.
            "-Wno-unused-variable", "-Istubs", "-I../support/stubs",
            "-I../../firmware/p4-core/components/hot_cue_store/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-o", "test_hot_cue_store_nvs.exe", "test_hot_cue_store_nvs.c",
            "../../firmware/p4-core/components/hot_cue_store/hot_cue_store.c",
            "../../firmware/p4-core/components/hot_cue_store/memory_cue_store.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c"
        )
    },
    @{
        Name = "deck_core_dual"
        Dir = "tests/deck_core_dual"
        Target = "test_deck_core_dual.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-Wno-unused-variable", "-Wno-unused-parameter",
            "-DDECK_CORE_PC_TEST",
            # Local stubs first: this suite deliberately keeps a wall-clock
            # esp_timer.h and its own audio_engine.h component fake.
            "-Istubs",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/beat_jump/include",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-I../../firmware/p4-core/components/control_link/include",
            "-I../../firmware/p4-core/components/hot_cue_store/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_deck_core_dual.exe",
            "test_deck_core_dual.c",
            "control_link_stub.c",
            "control_link_sink_wrapper.c",
            "hot_cue_store_stub.c",
            "../deck_loaded_track_store/anlz_clone_stub.c",
            "../../firmware/p4-core/components/library/anlz_snapshot.c",
            "../../firmware/p4-core/components/beat_jump/beat_jump.c",
            "../../firmware/p4-core/components/control_link/flx4_led_snapshot.c",
            "../../firmware/p4-core/components/deck_core/deck_loaded_track_store.c",
            "../../firmware/p4-core/components/deck_core/deck_load_lock.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c",
            "deck_core_test_snapshot_wrapper.c",
            "../../firmware/p4-core/components/deck_core/deck_net_sync.c", "-lm"
        )
    },
    @{
        Name = "audio_pcm_timeline"
        MinTestsRun = 309
        Dir = "tests/audio_pcm_timeline"
        Target = "test_audio_pcm_timeline.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-o", "test_audio_pcm_timeline.exe",
            "test_audio_pcm_timeline.c",
            "../../firmware/p4-core/components/audio_engine/audio_pcm_timeline.c"
        )
    },
    @{
        Name = "deck_core_dual_scratch"
        Dir = "tests/deck_core_dual"
        Target = "test_deck_core_dual_scratch.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-Wno-unused-variable", "-Wno-unused-parameter",
            "-DDECK_CORE_PC_TEST", "-DCONFIG_AUDIO_SCRATCH_ENABLED=1",
            "-Istubs",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/beat_jump/include",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-I../../firmware/p4-core/components/control_link/include",
            "-I../../firmware/p4-core/components/hot_cue_store/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_deck_core_dual_scratch.exe",
            "test_deck_core_dual.c",
            "control_link_stub.c",
            "control_link_sink_wrapper.c",
            "hot_cue_store_stub.c",
            "../deck_loaded_track_store/anlz_clone_stub.c",
            "../../firmware/p4-core/components/library/anlz_snapshot.c",
            "../../firmware/p4-core/components/beat_jump/beat_jump.c",
            "../../firmware/p4-core/components/control_link/flx4_led_snapshot.c",
            "../../firmware/p4-core/components/deck_core/deck_loaded_track_store.c",
            "../../firmware/p4-core/components/deck_core/deck_load_lock.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c",
            "deck_core_test_snapshot_wrapper.c",
            "../../firmware/p4-core/components/deck_core/deck_net_sync.c", "-lm"
        )
    },
    @{
        Name = "flx4_led_snapshot"
        Dir = "tests/flx4_led_snapshot"
        Target = "test_flx4_led_snapshot.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/control_link/include",
            "-o", "test_flx4_led_snapshot.exe",
            "test_flx4_led_snapshot.c",
            "../../firmware/p4-core/components/control_link/flx4_led_snapshot.c"
        )
    },
    @{
        Name = "ui_library"
        MinTestsRun = 48
        Dir = "tests/ui_library"
        Target = "test_ui_library.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-std=c99",
            "-DUI_LIBRARY_HOST_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_library.exe",
            "test_ui_library.c",
            "../../firmware/p4-core/components/ui/ui_library.c"
        )
    },
    @{
        Name = "p4_ota_policy"
        Dir = "tests/p4_ota"
        Target = "test_p4_ota_policy.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/p4_ota/include",
            "-o", "test_p4_ota_policy.exe",
            "test_p4_ota_policy.c",
            "../../firmware/p4-core/components/p4_ota/p4_ota_policy.c"
        )
    },
    @{
        Name = "ota_manifest"
        Dir = "tests/ota_manifest"
        Target = "test_ota_manifest.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/common/ota_manifest/include",
            "-o", "test_ota_manifest.exe",
            "test_ota_manifest.c",
            "../../firmware/common/ota_manifest/ota_manifest.c"
        )
    },
    @{
        Name = "ui_overlay_map"
        Dir = "tests/ui_overlay_map"
        Target = "test_ui_overlay_map.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_overlay_map.exe", "test_ui_overlay_map.c",
            "../../firmware/p4-core/components/ui/ui_overlay_map.c"
        )
    },
    @{
        Name = "p4_startup_gate"
        Dir = "tests/p4_startup_gate"
        Target = "test_p4_startup_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c11",
            "-I../../firmware/common/firmware_health/include",
            "-o", "test_p4_startup_gate.exe", "test_p4_startup_gate.c",
            "../../firmware/common/firmware_health/p4_startup_gate.c"
        )
    },
    @{
        Name = "firmware_resources"
        Dir = "tests/firmware_resources"
        Target = "test_firmware_resources.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c11",
            "-Istubs", "-I../support/stubs",
            "-I../../firmware/common/firmware_health/include",
            "-o", "test_firmware_resources.exe", "test_firmware_resources.c",
            "../../firmware/common/firmware_health/firmware_resources.c"
        )
    },
    @{
        Name = "firmware_health"
        Dir = "tests/p4_startup_gate"
        Target = "test_firmware_health.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c11",
            "-Istubs", "-I../support/stubs",
            "-I../../firmware/common/firmware_health/include",
            "-o", "test_firmware_health.exe", "test_firmware_health.c",
            "../../firmware/common/firmware_health/firmware_health.c"
        )
    },
    @{
        Name = "audio_engine_memory"
        Dir = "tests/audio_engine_memory"
        Target = "test_audio_engine_memory.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            "-Istubs", "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/service_log/include",
            "-o", "test_audio_engine_memory.exe", "test_audio_engine_memory.c",
            "../../firmware/p4-core/components/audio_engine/audio_engine_memory.c"
        )
    },
    @{
        Name = "audio_engine_memory_hs_isolation"
        Dir = "tests/audio_engine_memory"
        Target = "test_audio_engine_memory_hs.exe"
        Args = @(
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            "-DCONFIG_CONTROLLER_USB_HS_AUDIO_DIAGNOSTIC=1",
            "-Istubs", "-I../support/stubs",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/service_log/include",
            "-o", "test_audio_engine_memory_hs.exe", "test_audio_engine_memory.c",
            "../../firmware/p4-core/components/audio_engine/audio_engine_memory.c"
        )
    },
    @{
        Name = "ui_psram_allocator"
        Dir = "tests/ui_psram_allocator"
        Target = "test_ui_psram_allocator.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c99",
            "-DESP_PLATFORM", "-Istubs", "-o", "test_ui_psram_allocator.exe",
            "-I../../firmware/p4-core/components/ui/include",
            "test_ui_psram_allocator.c",
            "../../firmware/p4-core/components/ui/ui_psram_allocator.c"
        )
      },
      @{
        Name = "ui_settings"
        Dir = "tests/ui_settings"
        Target = "test_ui_settings.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DUI_SETTINGS_HOST_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/control_link/include",
            "-I../../firmware/p4-core/components/audio_recorder/include",
            "-I../../firmware/p4-core/components/service_log/include",
            "-I../support/stubs",
            "-o", "test_ui_settings.exe",
            "test_ui_settings.c",
            "../../firmware/p4-core/components/ui/ui_settings.c"
        )
    },
    @{
        Name = "ui_status"
        Dir = "tests/ui_status"
        Target = "test_ui_status.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DUI_STATUS_HOST_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/audio_engine/include",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-I../../firmware/p4-core/components/control_link/include",
            "-I../support/stubs",
            "-o", "test_ui_status.exe",
            "test_ui_status.c",
            "../../firmware/p4-core/components/ui/ui_status.c"
        )
    },
    @{
        Name = "wifi_link_retry"
        Dir = "tests/wifi_link_retry"
        Target = "test_wifi_link_retry.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/wifi_link/include",
            "-o", "test_wifi_link_retry.exe",
            "test_wifi_link_retry.c",
            "../../firmware/p4-core/components/wifi_link/wifi_link_control.c",
            "../../firmware/p4-core/components/wifi_link/wifi_link_retry.c"
        )
    },
    @{
        Name = "p4_ota_pull_status"
        Dir = "tests/p4_ota_pull_status"
        Target = "test_p4_ota_pull_status.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/p4_ota_pull_core/include",
            "-o", "test_p4_ota_pull_status.exe",
            "test_p4_ota_pull_status.c",
            "../../firmware/p4-core/components/p4_ota_pull_core/p4_ota_pull_status.c"
        )
    },
    @{
        Name = "p4_ota_pull_config"
        Dir = "tests/p4_ota_pull_config"
        Target = "test_p4_ota_pull_config.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/p4_ota_pull_core/include",
            "-o", "test_p4_ota_pull_config.exe",
            "test_p4_ota_pull_config.c",
            "../../firmware/p4-core/components/p4_ota_pull_core/p4_ota_pull_config.c"
        )
    },
    @{
        Name = "p4_ota_pull_gate"
        Dir = "tests/p4_ota_pull_gate"
        Target = "test_p4_ota_pull_gate.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/p4_ota_pull_core/include",
            "-o", "test_p4_ota_pull_gate.exe",
            "test_p4_ota_pull_gate.c"
        )
    },
    @{
        Name = "p4_ota_pull_manifest"
        Dir = "tests/p4_ota_pull_manifest"
        Target = "test_p4_ota_pull_manifest.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/p4_ota_pull_core/include",
            "-o", "test_p4_ota_pull_manifest.exe",
            "test_p4_ota_pull_manifest.c",
            "../../firmware/p4-core/components/p4_ota_pull_core/p4_ota_pull_manifest.c"
        )
    },
    @{
        Name = "ui_idle"
        Dir = "tests/ui_idle"
        Target = "test_ui_idle.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_idle.exe",
            "test_ui_idle.c",
            "../../firmware/p4-core/components/ui/ui_idle.c"
        )
    },
    @{
        Name = "ui_beat_fx_format"
        Dir = "tests/ui_beat_fx_format"
        Target = "test_ui_beat_fx_format.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/deck_core/include",
            "-I../../firmware/p4-core/components/control_link/include",
            "-I../support/stubs",
            "-o", "test_ui_beat_fx_format.exe",
            "test_ui_beat_fx_format.c",
            "../../firmware/p4-core/components/ui/ui_beat_fx_format.c"
        )
    },
    @{
        Name = "restart_diagnostics"
        Dir = "tests/restart_diagnostics"
        Target = "test_restart_diagnostics.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c11", "-O2",
            "-I../../firmware/p4-core/components/restart_diagnostics/include", "-Istubs",
            "-o", "test_restart_diagnostics.exe", "test_restart_diagnostics.c",
            "../../firmware/p4-core/components/restart_diagnostics/restart_diagnostics.c"
        )
    },
    @{
        Name = "web_crash_export"
        Dir = "tests/web_api_helpers"
        Target = "test_web_crash_export.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c99",
            "-I../../firmware/p4-core/components/web_server/include",
            "-o", "test_web_crash_export.exe", "test_web_crash_export.c",
            "../../firmware/p4-core/components/web_server/web_crash_export.c"
        )
    },
    @{
        Name = "web_api_helpers"
        Dir = "tests/web_api_helpers"
        Target = "test_web_api_helpers.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/web_server/include",
            "-o", "test_web_api_helpers.exe",
            "test_web_api_helpers.c",
            "../../firmware/p4-core/components/web_server/web_api_helpers.c",
            "../../firmware/p4-core/components/web_server/web_firmware_json.c"
        )
    },
    @{
        Name = "dns_reply"
        Dir = "tests/dns_reply"
        Target = "test_dns_reply.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/web_server/include",
            "-o", "test_dns_reply.exe",
            "test_dns_reply.c",
            "../../firmware/p4-core/components/web_server/dns_reply.c"
        )
    },
    @{
        Name = "ui_position_interpolator"
        Dir = "tests/ui_position_interpolator"
        Target = "test_ui_position_interpolator.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_position_interpolator.exe", "test_ui_position_interpolator.c",
            "../../firmware/p4-core/components/ui/ui_position_interpolator.c"
        )
    },
    @{
        Name = "ui_overview_motion"
        Dir = "tests/ui_overview_motion"
        Target = "test_ui_overview_motion.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-o", "test_ui_overview_motion.exe",
            "test_ui_overview_motion.c",
            "../../firmware/p4-core/components/ui/ui_overview_motion.c"
        )
    },
    @{
        Name = "ui_next_layout"
        Dir = "tests/ui_next_layout"
        Target = "test_ui_next_layout.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_layout.exe",
            "test_ui_next_layout.c",
            "../../firmware/p4-core/components/ui_next/ui_next_layout.c"
        )
    },
    @{
        Name = "ui_next_wave"
        Dir = "tests/ui_next_wave"
        Target = "test_ui_next_wave.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_wave.exe",
            "test_ui_next_wave.c",
            "../../firmware/p4-core/components/ui_next/ui_next_wave.c",
            "../../firmware/p4-core/components/ui_next/ui_next_theme.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_key"
        Dir = "tests/ui_next_key"
        Target = "test_ui_next_key.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_key.exe",
            "test_ui_next_key.c",
            "../../firmware/p4-core/components/ui_next/ui_next_key.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_text"
        Dir = "tests/ui_next_text"
        Target = "test_ui_next_text.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_text.exe",
            "test_ui_next_text.c",
            "../../firmware/p4-core/components/ui_next/ui_next_text.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_view"
        Dir = "tests/ui_next_view"
        Target = "test_ui_next_view.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_view.exe",
            "test_ui_next_view.c",
            "../../firmware/p4-core/components/ui_next/ui_next_view.c",
            "../../firmware/p4-core/components/ui_next/ui_next_key.c",
            "../../firmware/p4-core/components/ui_next/ui_next_text.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_format"
        Dir = "tests/ui_next_format"
        Target = "test_ui_next_format.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_format.exe",
            "test_ui_next_format.c",
            "../../firmware/p4-core/components/ui_next/ui_next_format.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_sync"
        Dir = "tests/ui_next_sync"
        Target = "test_ui_next_sync.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_sync.exe",
            "test_ui_next_sync.c",
            "../../firmware/p4-core/components/ui_next/ui_next_sync.c",
            "../../firmware/p4-core/components/ui_next/ui_next_wave.c",
            "-lm"
        )
    },
    @{
        Name = "ui_next_color"
        Dir = "tests/ui_next_color"
        Target = "test_ui_next_color.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui_next/include",
            "-o", "test_ui_next_color.exe",
            "test_ui_next_color.c",
            "../../firmware/p4-core/components/ui_next/ui_next_color.c",
            "-lm"
        )
    },
    @{
        Name = "ui_overview_window"
        Dir = "tests/ui_overview_window"
        Target = "test_ui_overview_window.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_overview_window.exe",
            "test_ui_overview_window.c",
            "../../firmware/p4-core/components/ui/ui_overview_window.c"
        )
    },
    @{
        Name = "ui_overview_scheduler"
        Dir = "tests/ui_overview_scheduler"
        Target = "test_ui_overview_scheduler.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_overview_scheduler.exe",
            "test_ui_overview_scheduler.c",
            "../../firmware/p4-core/components/ui/ui_overview_scheduler.c"
        )
    },
    @{
        Name = "ui_framebuffer_pair"
        Dir = "tests/ui_framebuffer_pair"
        Target = "test_ui_framebuffer_pair.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_framebuffer_pair.exe", "test_ui_framebuffer_pair.c",
            "../../firmware/p4-core/components/ui/ui_framebuffer_pair.c"
        )
    },
    @{
        Name = "ui_scanout_timing"
        Dir = "tests/ui_scanout_timing"
        Target = "test_ui_scanout_timing.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-Istubs", "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_scanout_timing.exe", "test_ui_scanout_timing.c",
            "../../firmware/p4-core/components/ui/ui_scanout_timing.c"
        )
    },
    @{
        Name = "ui_overview_grid"
        Dir = "tests/ui_overview_grid"
        Target = "test_ui_overview_grid.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_ui_overview_grid.exe",
            "test_ui_overview_grid.c",
            "../../firmware/p4-core/components/ui/ui_overview_grid.c"
        )
    },
    @{
        Name = "ui_overview_renderer"
        Dir = "tests/ui_overview_renderer"
        Target = "test_ui_overview_renderer.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-std=c99",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_ui_overview_renderer.exe",
            "test_ui_overview_renderer.c",
            "../../firmware/p4-core/components/ui/ui_overview_renderer.c",
            "../../firmware/p4-core/components/ui/ui_overview_grid.c",
            "../../firmware/p4-core/components/ui/ui_waveform_model.c"
        )
    },
    @{
        Name = "ui_artwork_jpeg"
        Dir = "tests/ui_artwork_jpeg"
        Target = "test_ui_artwork_jpeg.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../../firmware/p4-core/components/ui/include",
            "-o", "test_ui_artwork_jpeg.exe",
            "test_ui_artwork_jpeg.c",
            "../../firmware/p4-core/components/ui/ui_artwork_jpeg.c"
        )
    },
    @{
        Name = "ui_overview_wave_cache"
        Dir = "tests/ui_overview_wave_cache"
        Target = "test_ui_overview_wave_cache.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DANLZ_STANDALONE_TEST", "-DUI_OVERVIEW_WAVE_CACHE_TESTING",
            "-I../../firmware/p4-core/components/ui/include",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_ui_overview_wave_cache.exe",
            "test_ui_overview_wave_cache.c",
            "../../firmware/p4-core/components/ui/ui_overview_wave_cache.c",
            "../../firmware/p4-core/components/ui/ui_position_interpolator.c",
            "../../firmware/p4-core/components/ui/ui_overview_renderer.c",
            "../../firmware/p4-core/components/ui/ui_waveform_model.c",
            "../../firmware/p4-core/components/ui/ui_overview_grid.c"
        )
    },
    @{
        Name = "anlz"
        MinTestsRun = 41
        Dir = "tests/anlz"
        Target = "test_anlz.exe"
        Cleanup = @("test_synth.dat", "test_synth.ext")
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic",
            "-DANLZ_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_anlz.exe",
            "test_anlz.c",
            "../../firmware/p4-core/components/library/rekordbox_anlz.c"
        )
    },
    @{
        Name = "track_meta_cache"
        Dir = "tests/track_meta_cache"
        Target = "test_track_meta_cache.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c11",
            "-DTRACK_META_CACHE_STANDALONE_TEST",
            "-Wl,--wrap=fclose",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-I../../firmware/p4-core/components/sd_io_gate/include",
            "-o", "test_track_meta_cache.exe",
            "test_track_meta_cache.c",
            "../../firmware/p4-core/components/library/track_meta_cache.c"
        )
    },
    @{
        Name = "library_anlz"
        # PDB backend gating is now exercised by the bounded-page parser suite;
        # catalog publication copies parsed rows without incidental gate checks.
        MinTestsRun = 207
        Dir = "tests/library_anlz"
        Target = "test_library_anlz.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c11",
            "-DLIBRARY_LOAD_TRACE_HOST_TEST",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-o", "test_library_anlz.exe",
            "-DWIN32", "test_library_anlz.c",
            "../../firmware/p4-core/components/library/library.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c",
            "../../firmware/p4-core/components/library/library_load_trace.c"
        )
    },
    @{
        Name = "library_anlz_cache_write"
        MinTestsRun = 207
        Dir = "tests/library_anlz"
        Target = "test_library_anlz_cache_write.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c11",
            "-DLIBRARY_LOAD_TRACE_HOST_TEST", "-DCONFIG_LIBRARY_ANLZ_CACHE_WRITE=1",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/library/include",
            "-I../../firmware/p4-core/components/media_identity/include",
            "-I../../firmware/p4-core/components/media_io_gate/include",
            "-o", "test_library_anlz_cache_write.exe",
            "-DWIN32", "test_library_anlz.c",
            "../../firmware/p4-core/components/library/library.c",
            "../../firmware/p4-core/components/media_identity/media_identity.c",
            "../../firmware/p4-core/components/library/library_load_trace.c"
        )
    },
    @{
        Name = "rekordbox_pdb"
        Dir = "tests/rekordbox_pdb"
        Target = "test_pdb.exe"
        RunArgs = @("../fixtures/p4/export.pdb")
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic",
            "-DREKORDBOX_PDB_STANDALONE_TEST",
            "-I../../firmware/p4-core/components/library/include",
            "-o", "test_pdb.exe",
            "test_pdb.c",
            "../../firmware/p4-core/components/library/rekordbox_pdb.c"
        )
    },
    @{
        # Shared test infrastructure gets tested like production code: every
        # suite built on the fake RTOS inherits its behaviour, so a fake that
        # lies would turn broken firmware green.
        Name = "support_rtos"
        MinTestsRun = 108
        Dir = "tests/support_rtos"
        Target = "test_fake_rtos.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-I../support/rtos",
            "-I../support/stubs",
            "-o", "test_fake_rtos.exe",
            "test_fake_rtos.c",
            "../support/rtos/fake_rtos.c"
        )
    },
    @{
        # Backlight is the one setting driven by a continuous control, so it is
        # the one whose write pattern matters. Runs the real app_settings.c
        # against the fake RTOS and a counting NVS fake.
        Name = "app_settings"
        MinTestsRun = 46
        Dir = "tests/app_settings"
        Target = "test_app_settings.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror", "-std=c11",
            "-DAPP_SETTINGS_HOST_TEST",
            "-DCONFIG_BSP_PCM5102A_MAIN_OUT=1",
            "-DCONFIG_BSP_ES8311_MONITOR=0",
            "-Istubs",
            "-I../support/rtos",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/app_settings/include",
            "-o", "test_app_settings.exe",
            "test_app_settings.c",
            "../../firmware/p4-core/components/app_settings/app_settings.c",
            "../support/rtos/fake_rtos.c"
        )
    },
    @{
        Name = "board_adapter"
        Dir = "tests/board_adapter"
        Target = "test_board_capabilities.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c99", "-DBOARD_CAPABILITIES_PC_TEST",
            "-I../../firmware/p4-core/components/board_capabilities/include",
            "-o", "test_board_capabilities.exe", "test_board_capabilities.c",
            "../../firmware/p4-core/components/board_capabilities/board_capabilities.c"
        )
    },
    @{
        Name = "board_adapter_jc1060"
        Dir = "tests/board_adapter"
        Target = "test_board_capabilities_jc1060.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c99", "-DBOARD_CAPABILITIES_PC_TEST", "-DCONFIG_PAJONIIIR_BOARD_JC1060",
            "-I../../firmware/p4-core/components/board_capabilities/include",
            "-o", "test_board_capabilities_jc1060.exe", "test_board_capabilities.c",
            "../../firmware/p4-core/components/board_capabilities/board_capabilities.c"
        )
    },
    @{
        Name = "board_adapter_m3"
        Dir = "tests/board_adapter"
        Target = "test_board_capabilities_m3.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c99", "-DBOARD_CAPABILITIES_PC_TEST", "-DCONFIG_PAJONIIIR_BOARD_M3",
            "-I../../firmware/p4-core/components/board_capabilities/include",
            "-o", "test_board_capabilities_m3.exe", "test_board_capabilities.c",
            "../../firmware/p4-core/components/board_capabilities/board_capabilities.c"
        )
    },
    @{
        Name = "board_adapter_m3_hs_controller"
        Dir = "tests/board_adapter"
        Target = "test_board_capabilities_m3_hs.exe"
        Args = @(
            "-Wall", "-Wextra", "-Werror", "-std=c99", "-DBOARD_CAPABILITIES_PC_TEST", "-DCONFIG_PAJONIIIR_BOARD_M3", "-DCONFIG_BSP_M3_HS_CONTROLLER=1",
            "-I../../firmware/p4-core/components/board_capabilities/include",
            "-o", "test_board_capabilities_m3_hs.exe", "test_board_capabilities.c",
            "../../firmware/p4-core/components/board_capabilities/board_capabilities.c"
        )
    },
    @{
        Name = "controller_profile_manager"
        Dir = "tests/controller_profile_manager"
        Target = "test_controller_profile_manager.exe"
        Args = @(
            "-Wall", "-Wextra", "-Wpedantic", "-Werror=implicit-function-declaration", "-std=c99",
            "-DCONTROLLER_PROFILE_MANAGER_PC_TEST",
            "-I../support/stubs",
            "-I../../firmware/p4-core/components/controller_profile_manager/include",
            "-o", "test_controller_profile_manager.exe",
            "test_controller_profile_manager.c",
            "../../firmware/p4-core/components/controller_profile_manager/controller_profile_manager.c"
        )
    }
)

$created = New-Object System.Collections.Generic.List[string]

if ($ListSuites) {
    $tests | ForEach-Object { $_.Name }
    exit 0
}
if ($Suite.Count -gt 0) {
    foreach ($name in $Suite) {
        if ($name -notin $tests.Name) { throw "Unknown suite: $name. Use -ListSuites." }
    }
    $tests = @($tests | Where-Object { $_.Name -in $Suite })
}

foreach ($test in $tests) {
    $dir = Join-Path $RepoRoot $test.Dir
    $target = Join-Path $dir $test.Target
    Invoke-Step -Name "build $($test.Name)" -WorkingDirectory $dir -Executable $Gcc.Source -Arguments $test.Args
    $created.Add($target)
    $runArgs = @()
    if ($test.ContainsKey("RunArgs")) {
        $runArgs = $test.RunArgs
    }
    $minTestsRun = 0
    if ($test.ContainsKey("MinTestsRun")) {
        $minTestsRun = $test.MinTestsRun
    }
    Invoke-Step -Name "run $($test.Name)" -WorkingDirectory $dir -Executable $target `
                -Arguments $runArgs -MinTestsRun $minTestsRun
}

if ($Suite.Count -gt 0) {
    if (-not $KeepArtifacts) {
        foreach ($target in $created) { Remove-Item -LiteralPath $target -Force }
    }
    Write-Host "Selected functional suites passed; full regression gate was not requested."
    exit 0
}

# Prefer the ESP-IDF virtualenv interpreter: it is the one guaranteed to carry a
# working `cryptography`. A bare `python` from PATH may be an unrelated install
# whose cryptography bindings fail to load, which would fail this suite for
# reasons that have nothing to do with the code under test.
$pythonSource = $null
$isWindowsHost = $env:OS -eq "Windows_NT"
$pythonCandidates = @()
if ($env:IDF_PYTHON_ENV_PATH) {
    $pythonCandidates += $env:IDF_PYTHON_ENV_PATH
}
if ($isWindowsHost) {
    # ESP-IDF 6.0.x first, then the 5.5 profile that older workstations still have.
    $pythonCandidates += "C:\Espressif\python_env\idf6.0_py3.13_env"
    $pythonCandidates += "C:\Espressif\python_env\idf6.0_py3.11_env"
    $pythonCandidates += "C:\Espressif\python_env\idf5.5_py3.11_env"
}

# Interpreter must actually carry a working `cryptography`, not merely exist.
# The gcc these suites need lives in C:\msys64\ucrt64\bin, and prepending that to
# PATH (as the documented workflow does) shadows the system python with msys2's,
# which has no cryptography - the signing suite then failed for a reason that has
# nothing to do with the code under test.
function Test-PythonHasCryptography {
    param([string]$Exe)
    if (-not $Exe -or -not (Test-Path -LiteralPath $Exe)) { return $false }
    $previousErrorAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $Exe "-c" "import cryptography" 2>&1 | Out-Null
        return $LASTEXITCODE -eq 0
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
}

$pythonProbes = @()
foreach ($candidate in $pythonCandidates) {
    if ($isWindowsHost) {
        $relativeExe = "Scripts\python.exe"
    } else {
        $relativeExe = "bin/python"
    }
    $pythonProbes += (Join-Path $candidate $relativeExe)
}
foreach ($name in @("python", "python3")) {
    foreach ($command in @(Get-Command $name -All -ErrorAction SilentlyContinue)) {
        if ($command.Source) { $pythonProbes += $command.Source }
    }
}
foreach ($probe in $pythonProbes) {
    if (Test-PythonHasCryptography -Exe $probe) { $pythonSource = $probe; break }
}
if (-not $pythonSource) {
    if ($Qualification) { throw "Qualification requires Python cryptography; OTA tests cannot be skipped" }
    $usable = ($pythonProbes | Select-Object -Unique) -join ", "
    Write-Warning "no python with the 'cryptography' module found (tried: $usable); SKIPPING the OTA signing tests"
}
if ($pythonSource) {
    Invoke-Step -Name "run restart capture decoder regressions" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/restart_diagnostics/test_decode_restart_capture.py")
    Invoke-Step -Name "run board-aware project version qualification" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_project_version.py")
    Invoke-Step -Name "run explicit S2 DMA policy admission" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_s2_dma_policy.py")
    Invoke-Step -Name "run relocated board build verifier" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_build_verifier.py")
    Invoke-Step -Name "run private JC8012 PPA preparation" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_jc8012_preparation.py")
    Invoke-Step -Name "run incremental board identity generation" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_build_identity.py")
    Invoke-Step -Name "run M3 DMA reclock boundary" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/board_adapter/test_m3_dma_reclock.py")
    Invoke-Step -Name "run Wi-Fi lifecycle fault injection" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/wifi_link_retry/test_lifecycle_review.py")
    Invoke-Step -Name "run USB manager startup completion isolation" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/controller_usb_host/test_manager_startup_completion.py")
    Invoke-Step -Name "run ota_signing" `
        -WorkingDirectory (Join-Path $RepoRoot "tests/ota_signing") `
        -Executable $pythonSource `
        -Arguments @("test_ota_signing.py")
    Invoke-Step -Name "run preserving M3 factory migration" `
        -WorkingDirectory $RepoRoot -Executable $pythonSource `
        -Arguments @("tests/m3_factory_migration/test_migration.py")
}

$powerShell = Get-Command pwsh -ErrorAction SilentlyContinue
if (-not $powerShell) {
    $powerShell = Get-Command powershell -ErrorAction Stop
}
Invoke-Step -Name "run OTA release helper tests" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tests/ota_packaging/test_ota_release_helpers.ps1")

Invoke-Step -Name "preserve matching local ELF/map debug artifacts" `
    -WorkingDirectory $RepoRoot -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tests/ota_packaging/test_debug_artifacts.ps1")

Invoke-Step -Name "run P4 lifecycle harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_lifecycle_cycle.ps1", "-SelfTest")

Invoke-Step -Name "run P4 lifecycle I/J batch self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_lifecycle_ij_batch.ps1", "-SelfTest")

Invoke-Step -Name "run P4 lifecycle Group K harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_lifecycle_k.ps1", "-Cycle", "2", "-SelfTest")

Invoke-Step -Name "run P4 lifecycle Group L harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_lifecycle_l.ps1", "-Cycle", "2", "-SelfTest")

Invoke-Step -Name "run P4 release qualification harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_release_qualification.ps1", "-SelfTest")

Invoke-Step -Name "run P4 duplicate raw track-ID acceptance harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_duplicate_track_id_acceptance.ps1", "-SelfTest")

Invoke-Step -Name "run P4 UAC transition stress harness self-test" `
    -WorkingDirectory $RepoRoot `
    -Executable $powerShell.Source `
    -Arguments @("-NoProfile", "-File", "tools/run_p4_uac_transition_stress.ps1", "-SelfTest")

if (-not $KeepArtifacts) {
    foreach ($path in $created) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
        }
    }
    foreach ($test in $tests) {
        if (-not $test.ContainsKey("Cleanup")) {
            continue
        }
        $dir = Join-Path $RepoRoot $test.Dir
        foreach ($name in $test.Cleanup) {
            $path = Join-Path $dir $name
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force
            }
        }
    }
}

Write-Host "P4 host tests passed."

Assert-FileContains `
    -Name "p4 USB storage reconciles desired/current state and retries mount failures" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_storage.c") `
    -LiteralPatterns @("usb_storage_session_t", "usb_storage_session_on_disconnect", "usb_storage_recovery_observe", "usb_storage_recovery_cycle_due", "ulTaskNotifyTake", "MOUNT_RETRY_MAX_MS", "retrying in %u ms", "desired_matches(", "publish_desired_disconnect")

Assert-FileContains `
    -Name "p4 USB teardown detaches sole-owner handles before destructive cleanup" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_storage.c") `
    -LiteralPatterns @("usb_media_mount_t *released_mount = s_mount", "s_mount = NULL", "s_msc_dev = NULL", "usb_media_unmount(released_mount)", "msc_host_uninstall_device(released_handle)")

Assert-FileContains `
    -Name "p4 USB MSC patch preserves callback ownership through hot-unplug teardown" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/cmake/apply_usb_host_msc_teardown_patch.cmake") `
    -LiteralPatterns @("usb_host_transfer_free(dev->xfer)", "dev->xfer = NULL", "vSemaphoreDelete(dev->transfer_done)", "DEFAULT_XFER_SIZE   (8 * 1024)", "return ESP_ERR_INVALID_SIZE", "if (xfer == NULL)", "fail-closed source")

Assert-FileContains `
    -Name "p4 USB media bounds every FatFS transfer by bytes, not sector count" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_media_mount.c") `
    -LiteralPatterns @("USB_MEDIA_MAX_XFER_BYTES", "max_transfer_sectors", "USB_MEDIA_MAX_XFER_BYTES / sector_size", "batch = max_batch")

Assert-FileContains `
    -Name "p4 USB Rekordbox probe distinguishes absent export from transport failure" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_media_mount.c") `
    -LiteralPatterns @("probe_rekordbox_export", "errno == ENOENT || errno == ENOTDIR", "return ESP_ERR_MSC_MOUNT_FAILED", "usb_media_unmount(candidate_mount)")

Assert-FileContains `
    -Name "p4 status exposes USB storage hot-plug lifecycle evidence" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("usb_storage_diagnostics_t storage_diag", "storage_diag.connect_events", "storage_diag.mount_attempts", "storage_diag.last_uninstall_result", "usb_storage_get_diagnostics")

Assert-FileDoesNotContain `
    -Name "p4 USB root-port recovery is not disabled by a firmware-lifetime seen-device latch" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_storage.c") `
    -LiteralPatterns @("s_seen_device")

# The session ownership transitions have host behaviour coverage; this guard
# separately pins that callback delivery remains level-state/notification based.
Assert-FileDoesNotContain `
    -Name "p4 USB disconnect is not dependent on a finite event queue" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/usb_storage/usb_storage.c") `
    -LiteralPatterns @("xQueueSend(s_queue", "s_event_drop_count")

# Behaviour for this is covered by tests/library_anlz/test_library_anlz.c
# (nonzero duration survives enrichment; zero duration falls back to the last
# beat). The gate below only pins that the rule lives in the producer rather than
# being re-applied by each caller through a compilation wrapper.
Assert-FileContains `
    -Name "p4 ANLZ enrichment treats the beatgrid as a duration fallback only" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/library.c") `
    -LiteralPatterns @("if (track->duration_ms == 0u && meta->beat_count > 0 && meta->beats)")

Assert-FileContains `
    -Name "p4 library builds its real implementation, not a duration wrapper" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/CMakeLists.txt") `
    -LiteralPatterns @('"library.c"', '"track_meta_cache.c"')

Assert-FileContains `
    -Name "p4 defaults suppress brownout-prone ANLZ cache writes" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @("# CONFIG_LIBRARY_ANLZ_CACHE_WRITE is not set")

Write-Host "==> static p4 pull OTA accepts trusted cross-signed certificate chains"
$sdkconfigDefaults = Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults"
if (-not ((Get-Content -LiteralPath $sdkconfigDefaults) -contains `
        "CONFIG_MBEDTLS_CERTIFICATE_BUNDLE_CROSS_SIGNED_VERIFY=y")) {
    throw "cross-signed certificate-chain support must be active in sdkconfig.defaults"
}
Write-Host "    PASS"

Invoke-ApiContract

# Components whose `#include "<impl>.c"` compilation wrapper has been retired.
# Each one's production behaviour now lives in the file the build actually names,
# so reintroducing a wrapper here would quietly restore preprocessor symbol
# renaming, duplicate legacy code in the image, and (for audio_engine) an
# incomplete-type tentative definition that is a C11 constraint violation.
foreach ($retired in @(
    @{ Board = "main-deck-p4";     Component = "bsp_jc4880";                 Wrapper = "bsp_jc4880_single_fb.c" },
    @{ Board = "main-deck-p4";     Component = "ui";                         Wrapper = "ui_lvgl_backend_single_fb.c" },
    @{ Board = "main-deck-p4";     Component = "web_server";                 Wrapper = "web_server_fixed.c" },
    @{ Board = "main-deck-p4";     Component = "deck_core";                  Wrapper = "deck_core_live_led.c" },
    @{ Board = "main-deck-p4";     Component = "app_settings";               Wrapper = "app_settings_fixed.c" },
    @{ Board = "main-deck-p4";     Component = "wifi_link";                  Wrapper = "wifi_link_leased.c" },
    @{ Board = "main-deck-p4";     Component = "p4_ota_pull";                Wrapper = "p4_ota_pull_leased.c" },
    @{ Board = "main-deck-p4";     Component = "library";                    Wrapper = "library_duration_fixed.c" },
    @{ Board = "main-deck-p4";     Component = "library";                    Wrapper = "rekordbox_anlz_fixed.c" },
    @{ Board = "main-deck-p4";     Component = "library";                    Wrapper = "track_meta_cache_fixed.c" },
    @{ Board = "main-deck-p4";     Component = "audio_engine";               Wrapper = "audio_engine_ordered.c" },
    @{ Board = "main-deck-p4";     Component = "controller_profile_manager"; Wrapper = "controller_profile_manager_ordered.c" }
)) {
    $componentBase = if ($retired.Component -eq "bsp_jc4880") {
        "firmware/boards/jc4880/bsp_jc4880"
    } else {
        "firmware/p4-core/components/$($retired.Component)"
    }
    $wrapperPath = Join-Path $RepoRoot "$componentBase/$($retired.Wrapper)"
    Write-Host ("==> static retired compilation wrapper {0} stays deleted" -f $retired.Wrapper)
    if (Test-Path -LiteralPath $wrapperPath) {
        throw ("retired compilation wrapper reappeared: {0}" -f $wrapperPath)
    }
    Assert-FileDoesNotContain `
        -Name ("{0} does not build through {1}" -f $retired.Component, $retired.Wrapper) `
        -Path (Join-Path $RepoRoot "$componentBase/CMakeLists.txt") `
        -LiteralPatterns @($retired.Wrapper)
}

Assert-FileContains `
    -Name "p4 audio_engine builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "audio_engine.c"')

Assert-FileContains `
    -Name "p4 controller profile manager builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/controller_profile_manager/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "controller_profile_manager.c"')

Assert-FileContains `
    -Name "p4 BSP builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/boards/jc4880/bsp_jc4880/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "bsp_jc4880.c"')

Assert-FileContains `
    -Name "p4 microSD shares the IDF6 SDMMC controller already owned by ESP-Hosted" `
    -Path (Join-Path $RepoRoot "firmware/boards/jc-common/board_peripherals.c") `
    -LiteralPatterns @(
        "CONFIG_ESP_HOSTED_SDIO_HOST_INTERFACE",
        "bsp_sdmmc_host_already_initialized",
        "host.slot = SDMMC_HOST_SLOT_0",
        "host.init = bsp_sdmmc_host_already_initialized",
        "default slot-aware deinit_p callback"
    )

Assert-FileContains `
    -Name "p4 app_settings builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/app_settings/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "app_settings.c"')

Assert-FileContains `
    -Name "p4 pull OTA reserves and releases the transition lease itself" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @("wifi_transition_lease_acquire(WIFI_TRANSITION_OWNER_OTA)", "wifi_transition_lease_release(WIFI_TRANSITION_OWNER_OTA)", "Deliberately keeps the transition lease")

# Absence of a preprocessor #define; invisible to the compiler by the time
# any contract could observe it.
Assert-FileDoesNotContain `
    -Name "p4 pull OTA does not hook vTaskDelete to release the lease" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/p4_ota_pull.c") `
    -LiteralPatterns @("#define vTaskDelete")

Assert-FileContains `
    -Name "p4 pull OTA builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_ota_pull/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "p4_ota_pull.c"')

Assert-FileContains `
    -Name "p4 Wi-Fi probe reserves and releases the transition lease itself" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("wifi_transition_lease_acquire(WIFI_TRANSITION_OWNER_PROBE)", "wifi_transition_lease_release(WIFI_TRANSITION_OWNER_PROBE)")

Assert-FileContains `
    -Name "p4 Wi-Fi ON/OFF control cannot tear down ESP-Hosted during OTA" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @(
        "wifi_transition_lease_acquire(WIFI_TRANSITION_OWNER_CONTROL)",
        "wifi_transition_lease_release(WIFI_TRANSITION_OWNER_CONTROL)",
        "re-sample it under the control lock before touching hardware"
    )

# Absence of a preprocessor #define; see the p4_ota_pull gate above.
Assert-FileDoesNotContain `
    -Name "p4 wifi_link does not hook vTaskDelete to release the lease" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/wifi_link.c") `
    -LiteralPatterns @("#define vTaskDelete")

Assert-FileContains `
    -Name "p4 wifi_link builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/wifi_link/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "wifi_link.c"')

Assert-FileContains `
    -Name "p4 deck LEDs leave through the single beat-jump-aware send helper" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/deck_core.c") `
    -LiteralPatterns @("static void deck_send_led(", "deck_send_led(led, state, deck)", "publish_state_snapshot();")

Assert-FileContains `
    -Name "p4 deck_core builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/deck_core/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "deck_core.c"')

# bsp_jc4880.h pulls in esp_lcd/esp_codec_dev, which the host toolchain does not
# build, so this stays a text check rather than a compile contract.
Assert-FileContains `
    -Name "p4 display shares one authoritative framebuffer count" `
    -Path (Join-Path $RepoRoot "firmware/boards/jc4880/bsp_jc4880/include/bsp_jc4880.h") `
    -LiteralPatterns @("BSP_LCD_FRAMEBUFFER_COUNT 1")

Assert-FileContains `
    -Name "p4 display allocates only the framebuffer the backend actually uses" `
    -Path (Join-Path $RepoRoot "firmware/boards/jc4880/bsp_jc4880/bsp_jc4880.c") `
    -LiteralPatterns @(".num_fbs            = BSP_LCD_FRAMEBUFFER_COUNT", "_Static_assert(BSP_LCD_FRAMEBUFFER_COUNT == 1u")

Assert-FilePatternsOrdered `
    -Name "p4 product boot forces the retired speaker PA low before settings load" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/p4_app/app_main.c") `
    -LiteralPatterns @("bsp_audio_force_safe_boot_state()", "app_settings_init()")

Assert-FileContains `
    -Name "p4 retired speaker route is compile-time rejected and keeps PA low" `
    -Path (Join-Path $RepoRoot "firmware/boards/jc-common/board_peripherals.c") `
    -LiteralPatterns @("BSP_SPEAKER_ROUTE_RETIRED", "gpio_set_level(BSP_AUDIO_PA_GPIO, 0)", "ESP_ERR_NOT_SUPPORTED")

Assert-FileContains `
    -Name "p4 LVGL backend requests the shared framebuffer count" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_lvgl_backend.c") `
    -LiteralPatterns @("BSP_LCD_FRAMEBUFFER_COUNT", "esp_lcd_dpi_panel_get_frame_buffer")

Assert-FileContains `
    -Name "p4 firmware status strings are escaped before JSON formatting" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("web_collect_p4_ota_status", "web_firmware_json_escape_in_place")

Assert-FileContains `
    -Name "p4 web loop actions go through deck_core, not straight to the audio engine" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("web_queue_loop_set", "web_queue_loop_clear", "deck_core_queue_remote_event(&ev)")

# api_control_handler and the embedded status formatter are file-static ESP-IDF
# handlers, so the firmware build plus this narrow source contract are the
# available host-side guard for the web-to-deck_core SYNC route.
Assert-FileContains `
    -Name "p4 web sync uses authoritative deck_core state" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @(
        "web_queue_sync",
        "CTRL_ID_DECK1_SYNC",
        "CTRL_ID_DECK2_SYNC",
        'strcmp(action, "sync")',
        '\"sync_enabled\":%s',
        '\"sync_master\":%s'
    )

# The symbols exist and are reachable by design - they are simply the wrong
# call for this component - so no link contract can express it.
Assert-FileDoesNotContain `
    -Name "p4 web server never mutates the audio engine loop directly" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("audio_engine_deck_set_loop", "audio_engine_deck_clear_loop")

Assert-FileContains `
    -Name "p4 web server builds its real source" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "web_server.c"')

Assert-FileContains `
    -Name "p4 OTA handlers consume fragmented request bodies completely" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/web_server/web_server.c") `
    -LiteralPatterns @("while (len < wanted)", "wanted - len", "while (manifest_received < sizeof(manifest_header))")

Assert-FileContains `
    -Name "p4 product defaults explicitly disable the recorder" `
    -Path (Join-Path $RepoRoot "firmware/main-deck-p4/sdkconfig.defaults") `
    -LiteralPatterns @("# CONFIG_AUDIO_RECORDER_ENABLED is not set")

Assert-FileContains `
    -Name "p4 recorder requires an explicit storage experiment" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_recorder/CMakeLists.txt") `
    -LiteralPatterns @("if(CONFIG_AUDIO_RECORDER_ENABLED AND", "CONFIG_AUDIO_RECORDER_EXPERIMENTAL_BUILD", "PAJONIIIR_STORAGE_EXPERIMENT", "release enablement remains blocked")

Assert-FileContains `
    -Name "production ANLZ walker rejects partial section envelopes" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_anlz.c") `
    -LiteralPatterns @("advance > file_len - pos", "pos == file_len ? TAG_WALK_ABSENT : TAG_WALK_MALFORMED")

# File-static functions: nothing outside the translation unit can link
# against them, so absence is only observable as text.
Assert-FileDoesNotContain `
    -Name "production ANLZ parser has no byte-scan tag fallback" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_anlz.c") `
    -LiteralPatterns @("scan_bytes_for_tag", "find_tag(")

# Absence of a #define over fread/fgetc; a macro leaves no symbol behind.
Assert-FileDoesNotContain `
    -Name "production ANLZ parser routes every read through the checked helpers" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/rekordbox_anlz.c") `
    -LiteralPatterns @("#define fread", "#define fgetc")

Assert-FileContains `
    -Name "library sorting uses immutable records and compact double-buffered order" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/library.c") `
    -LiteralPatterns @("typedef uint16_t library_order_entry_t", "s_track_buf[2]", "s_order_buf[2]", "library_slot_for_row_unlocked", "sizeof(library_order_entry_t)", "qsort(order")

Assert-FileContains `
    -Name "library UI bounds LVGL cells to one eight-row page" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("UI_LIBRARY_PAGE_ROWS", "ui_library_page_for_selection", "lv_table_set_row_count(s_library_table, (uint32_t)page.row_count)", "lv_obj_clear_flag(s_library_table, LV_OBJ_FLAG_SCROLLABLE)", "PREV", "NEXT", "PAGE %d/%d")

Assert-FileContains `
    -Name "library source defines production selected-row helpers directly" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/library.c") `
    -LiteralPatterns @("void library_set_selected_track_index", "int library_selected_track_index")

Assert-FileDoesNotContain `
    -Name "library sources no longer contain selected-track mock aliases" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/library/library.c") `
    -LiteralPatterns @("mock_library_load_track_to_deck", "mock_library_get_current_track_index")

Assert-FileDoesNotContain `
    -Name "shared UI sources use only production selected-track names" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui.c") `
    -LiteralPatterns @("mock_library_load_track_to_deck", "mock_library_get_current_track_index")

Assert-FileDoesNotContain `
    -Name "shared library UI source uses only production selected-track names" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui_library.c") `
    -LiteralPatterns @("mock_library_load_track_to_deck", "mock_library_get_current_track_index")

Assert-FileContains `
    -Name "firmware UI compiles shared sources directly" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/CMakeLists.txt") `
    -LiteralPatterns @('SRCS "ui.c"', '"ui_library.c"')

# Build-file content.
Assert-FileDoesNotContain `
    -Name "firmware UI source-local selected API bridges stay retired" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/CMakeLists.txt") `
    -LiteralPatterns @("ui_selected_api.c", "ui_library_selected_api.c")

Assert-FileContains `
    -Name "UI simulator library implements production selected-track API" `
    -Path (Join-Path $RepoRoot "tests/ui_simulator/simulator_library.c") `
    -LiteralPatterns @("void library_set_selected_track_index", "int library_selected_track_index")

Assert-FileDoesNotContain `
    -Name "UI simulator library has no mock selected-track API" `
    -Path (Join-Path $RepoRoot "tests/ui_simulator/simulator_library.c") `
    -LiteralPatterns @("mock_library_load_track_to_deck", "mock_library_get_current_track_index")

Assert-FileContains `
    -Name "UI simulator deck hooks have explicit simulator names" `
    -Path (Join-Path $RepoRoot "tests/ui_simulator/simulator_mocks.c") `
    -LiteralPatterns @("ui_simulator_deck_set_position", "ui_simulator_deck_set_playing", "ui_simulator_deck_toggle_play", "ui_simulator_deck_toggle_master_tempo")

Assert-FileDoesNotContain `
    -Name "shared UI has no mock deck hooks" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/ui/ui.c") `
    -LiteralPatterns @("mock_deck_set_position", "mock_deck_set_playing", "mock_deck_toggle_play", "mock_deck_toggle_master_tempo")

Assert-FileDoesNotContain `
    -Name "UI simulator mocks have no mock deck hooks" `
    -Path (Join-Path $RepoRoot "tests/ui_simulator/simulator_mocks.c") `
    -LiteralPatterns @("mock_deck_set_position", "mock_deck_set_playing", "mock_deck_toggle_play", "mock_deck_toggle_master_tempo")

Assert-FileContains `
    -Name "migration CI runs UI simulator screenshot gate" `
    -Path (Join-Path $RepoRoot ".github/workflows/esp-idf-6-migration.yml") `
    -LiteralPatterns @("Run UI simulator screenshot gate", "run_ui_simulator_e2e.ps1", "ui-simulator.log")


Assert-FileContains `
    -Name "firmware loader binds the fixed cache instead of allocating the whole track" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("heap_caps_malloc(AUDIO_FW_CACHE_BYTES", "audio_fw_preload_bind_cache", "audio_compressed_cache_prefetch", "ae_fw_cache_read_at", "drflac_open(ae_flac_cache_read")

# Mixed: an error string and file-static calls, none of them linkable.
Assert-FileDoesNotContain `
    -Name "firmware audio never requires one contiguous allocation per compressed track" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_engine/audio_engine.c") `
    -LiteralPatterns @("TRACK TOO LARGE", "heap_caps_malloc(track_bytes", "heap_caps_get_largest_free_block", "drflac_open_memory", "build_seek_table", "audio_fw_preload_chunk_bytes", "file_buf")

Assert-FileContains `
    -Name "recorder STOP closes admission and waits for active producers before drain" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_recorder/audio_recorder.c") `
    -LiteralPatterns @("audio_recorder_stop_gate_close", "audio_recorder_stop_gate_is_quiescent", "audio_recorder_stop_gate_try_enter")

Assert-FileContains `
    -Name "recorder finalize publishes only after patch sync and close succeed" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_recorder/audio_recorder_sink.c") `
    -LiteralPatterns @("audio_recorder_finalize_run", "recorder_finalize_patch", "recorder_finalize_sync", "recorder_finalize_close", "recorder_finalize_publish", "audio_recorder_sink_abort")

Assert-FileContains `
    -Name "recorder stop propagates writer and finalize failures" `
    -Path (Join-Path $RepoRoot "firmware/p4-core/components/audio_recorder/audio_recorder.c") `
    -LiteralPatterns @("checkpoint failed", "finalize failed; .part retained", "return s_last_error", "audio_recorder_sink_abort")

# Run the controller suites here as well as in the dedicated dual-USB CI job.
Invoke-Step -Name "run USB control completion ownership regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_control_retirement.py")
Invoke-Step -Name "run USB ancestry and dependency checkout contracts" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_dependency_contracts.py")
Invoke-Step -Name "run controller audio failure isolation regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_audio_fault_isolation.py")
Invoke-Step -Name "run deferred HS audio image gate regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_hs_audio_image_gate.py")
Invoke-Step -Name "run production HS scheduler capture regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_hs_start_capture.py")
Invoke-Step -Name "run shared USB host interrupt policy regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_host_interrupt_policy.py")
Invoke-Step -Name "run fixed internal ISO descriptor pool regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_isoc_descriptor_pool.py")
Invoke-Step -Name "run internal ISO payload allocation regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_isoc_payload.py")
Invoke-Step -Name "run per-root USB FIFO capacity regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_fifo_capacity.py")
Invoke-Step -Name "run USB ISO first-fault production capture" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_isoc_capture.py")
Invoke-Step -Name "run pinned HCD cache ownership regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_usb_cache_ownership.py")
Invoke-Step -Name "run task-context cache writeback bound regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_cache_writeback_bound.py")
Invoke-Step -Name "run Hosted shared SDMMC restart regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_hosted_shared_sdmmc.py")
Invoke-Step -Name "run diagnostic Wi-Fi TX limit regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_usb_host/test_wifi_tx_limit.py")
Invoke-Step -Name "run production I/O gate initialization regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/media_io_gate/test_production_init.py")
Invoke-Step -Name "run service log sync barrier regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/service_log/test_sync_barrier.py")
Invoke-Step -Name "run service log writer lifecycle regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/service_log/test_writer_lifecycle.py")
Invoke-Step -Name "run copied FatFs VFS fault boundary regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/service_log/test_fatfs_review.py")
Invoke-Step -Name "run copied FatFs mount ownership regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/service_log/test_fatfs_mount_lifecycle.py")
if (-not $pythonSource) { throw "Python is required for firmware lifecycle regression" }
Invoke-Step -Name "run firmware lifecycle regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_fw_runtime/test_firmware_lifecycle.py")
Invoke-Step -Name "run codec publication and media fault backoff regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_fw_runtime/test_review_boundaries.py")
Invoke-Step -Name "run production USB MAIN reconnect and loop EOF regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_fw_runtime/test_usb_sink_recovery.py")
Invoke-Step -Name "run production status memory JSON regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_engine_memory/test_memory_status_json.py")
Invoke-Step -Name "run production MT fallback consumer-clock handoff" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_fw_runtime/test_keylock_handoff.py")
Invoke-Step -Name "run firmware memory recall seek publication regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/audio_fw_runtime/test_memory_recall.py")
Invoke-Step -Name "run production board remote startup readiness regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/p4_startup_gate/test_board_remote_startup.py")
Invoke-Step -Name "run linked startup capture initialization contract" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/restart_diagnostics/test_startup_elf_contract.py")
Invoke-Step -Name "run production remote load progress and cancellation retirement" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/ui_library/test_remote_progress.py")
Invoke-Step -Name "run production web memory action queue mapping" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/web_api_helpers/test_memory_events.py")
Invoke-Step -Name "run production paired RGB565 fill regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/ui_framebuffer_pair/test_backend_fill.py")
Invoke-Step -Name "run production controller profile rescan regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_profile_manager/test_rescan_runtime.py")
Invoke-Step -Name "run production optional mDNS startup regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/web_api_helpers/test_mdns_startup.py")
Invoke-Step -Name "run production OTA receive lifecycle regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/p4_ota/test_receive_lifecycle.py")
Invoke-Step -Name "run production USB storage mount reconciliation regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/usb_storage_session/test_mount_reconciliation.py")
Invoke-Step -Name "run production network mutation lifecycle regression" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/deck_net_sync/test_network_lifecycle.py")
Invoke-Step -Name "run firmware artwork identity ownership regression" `
    -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/djlink/test_artwork_identity.py")
Invoke-Step -Name "run production DJ Link load queue contention regression" `
    -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/djlink/test_service_load_queue.py")

# Resolve the current PowerShell executable for both Windows PowerShell and pwsh.
$HostShell = (Get-Process -Id $PID).Path
foreach ($suite in @("controller_profile", "controller_runtime", "controller_usb_host", "controller_led_runtime")) {
    Invoke-Step -Name "run $suite" -WorkingDirectory $RepoRoot -Executable $HostShell `
        -Arguments @("-NoProfile", "-File", (Join-Path $PSScriptRoot "$suite/run_tests.ps1"))
}

Invoke-Step -Name "run profile compiler and converter" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/controller_profile_converter/test_convert_web_profile.py")

Invoke-Step -Name "run UI runtime memory budget gate" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/firmware_resources/test_runtime_budget.py")

Invoke-Step -Name "run offline M3 cue migration" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/cue_migration/test_cue_migration.py")

Invoke-Step -Name "run mandatory qualification fixture integrity" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/qualification/test_fixture_manifest.py")
Invoke-Step -Name "run read-only shared P4 reliability monitor" -WorkingDirectory $RepoRoot `
    -Executable $pythonSource -Arguments @("tests/reliability_monitor/test_monitor.py")

# Keep source-text contracts after executable suites: a stale UI spelling must
# not prevent functional regressions from running. Default CI still runs both.
Invoke-SourceContracts

# Windows PowerShell propagates $LASTEXITCODE as the script's exit status, so a
# script that ends after any native command inherits that command's code even
# when every check passed. Reaching here means nothing threw.
exit 0
