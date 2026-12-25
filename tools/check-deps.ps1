# 检查包边界。Odin 没有 Go 的 internal 机制，只能靠构建期脚本约束。
# 用法：
#   tools/check-deps.ps1              正常检查
#   tools/check-deps.ps1 -SelfTest    反向用例（临时加一条禁止 import，期望失败）

param(
    [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$script:fail = $false

function Fail-Check($message) {
    Write-Host "check-deps: $message" -ForegroundColor Red
    $script:fail = $true
}

function Test-ImportRules {
    Get-ChildItem "ap-web/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./ap-core/client$|\.\./ap-core/protocol$)') {
                    Fail-Check ('{0}: ap-web 不允许 import "{1}"（只允许 ap-core/client、ap-core/protocol）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-tui/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./ap-core/client$|\.\./ap-core/protocol$|\.\./lineedit$|\.\./ap-markdown$)') {
                    Fail-Check ('{0}: ap-tui 不允许 import "{1}"（只允许 ap-core/client、ap-core/protocol、lineedit、ap-markdown）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-core/client/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./platform$|\.\./protocol$)') {
                    Fail-Check ('{0}: ap-core/client 不允许 import "{1}"（只允许 ap-core/platform、ap-core/protocol）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-cli/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./ap-core$|\.\./ap-core/platform$|\.\./ap-core/protocol$|\.\./ap-core/tool$|tools$|skills$)') {
                    Fail-Check ('{0}: ap-cli 不允许 import "{1}"（只允许 apcore、tool、platform、protocol、tools、skills）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-cli/tools/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./\.\./ap-core/tool$|\.\./\.\./ap-core/platform$|\.\./\.\./ap-core/protocol$)') {
                    Fail-Check ('{0}: ap-cli/tools 不允许 import "{1}"（只允许 tool、platform、protocol）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-cli/skills/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./\.\./ap-core/platform$)') {
                    Fail-Check ('{0}: ap-cli/skills 不允许 import "{1}"（只允许 platform）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "magi/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./ap-core$|\.\./ap-core/platform$)') {
                    Fail-Check ('{0}: magi 不允许 import "{1}"（只允许 apcore、platform）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-markdown/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:)') {
                    Fail-Check ('{0}: ap-markdown 不允许 import 本地包 "{1}"（只允许 core:/base:/vendor:）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "lineedit/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:)') {
                    Fail-Check ('{0}: lineedit 不允许 import 本地包 "{1}"（只允许 core:/base:/vendor:）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-tray/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:)') {
                    Fail-Check ('{0}: ap-tray 不允许 import 本地包 "{1}"（只允许 core:/base:/vendor:）' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-core/engine/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./platform$|\.\./protocol$|\.\./tool$)') {
                    Fail-Check ('{0}: ap-core/engine 不允许 import "{1}"' -f $file, $path)
                }
            }
        }
    }

    Get-ChildItem "ap-core/tool/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|\.\./platform$|\.\./protocol$)') {
                    Fail-Check ('{0}: ap-core/tool 不允许 import "{1}"（只允许 platform、protocol）' -f $file, $path)
                }
            }
        }
    }

    foreach ($dir in @("ap-core/platform", "ap-core/protocol")) {
        Get-ChildItem "$dir/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
            $file = $_.FullName
            Get-Content $file | ForEach-Object {
                if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                    $path = $Matches[1]
                    if ($path -notmatch '^(core:|base:|vendor:)') {
                        Fail-Check ('{0}: {1} 不允许 import 本地包 "{2}"' -f $file, $dir, $path)
                    }
                }
            }
        }
    }

    Get-ChildItem "ap-core/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                if ($path -notmatch '^(core:|base:|vendor:|engine$|platform$|protocol$|tool$)') {
                    Fail-Check ('{0}: apcore 根包不允许 import "{1}"' -f $file, $path)
                }
            }
        }
    }

    $apSources = Get-ChildItem "ap-core/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content $_.FullName -Raw
    }
    if (($apSources -join "`n") -match '(?m)^main\s*::\s*proc') {
        Fail-Check "apcore 根包不允许定义 main（入口在 cmd/ap）"
    }

    # cmd/* 是薄入口：每个入口只允许 import 自己对应的库包。
    Get-ChildItem "cmd/*/*.odin" -ErrorAction SilentlyContinue | ForEach-Object {
        $file = $_.FullName
        $entry = $_.Directory.Name
        $own = if ($entry -eq "ap") { "../../ap-cli" } elseif ($entry -eq "magi-cli") { "../../magi" } else { "../../$entry" }
        Get-Content $file | ForEach-Object {
            if ($_ -match '^\s*import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"') {
                $path = $Matches[1]
                $expected = '^(core:|base:|vendor:|' + [regex]::Escape($own) + '$)'
                if ($path -notmatch $expected) {
                    Fail-Check ('{0}: cmd/{1} 入口只允许 import "{2}"' -f $file, $entry, $own)
                }
            }
        }
    }
}

function Test-ImportRules-Bool {
    $script:fail = $false
    Test-ImportRules
    return -not $script:fail
}

if ($SelfTest) {
    $probe = "ap-web/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package apweb`n`nimport `"../ap-core/engine`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：禁止 import 没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "ap-web/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package apweb`n`nimport `"../lineedit`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：ap-web import lineedit 没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "cmd/ap-web/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package main`n`nimport `"../../ap-core/engine`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：cmd 入口的禁止 import 没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "ap-cli/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package apcli`n`nimport `"../ap-core/engine`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：ap-cli 直接 import engine 没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "ap-core/engine/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package engine`n`nimport `"../../ap-cli/tools`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：engine 反向 import ap-cli/tools 没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "lineedit/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package lineedit`n`nimport `"../ap-core`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：lineedit 依赖本地包没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "ap-tray/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package aptray`n`nimport `"../ap-core`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：ap-tray 依赖本地包没有被检出" -ForegroundColor Red
        exit 1
    }

    $probe = "ap-markdown/__check_deps_probe.odin"
    Set-Content -Path $probe -Value "package apmarkdown`n`nimport `"../ap-tui`"" -Encoding utf8
    $ok = Test-ImportRules-Bool
    Remove-Item $probe -Force
    if ($ok) {
        Write-Host "check-deps: self-test 失败：ap-markdown 依赖本地包没有被检出" -ForegroundColor Red
        exit 1
    }
    Write-Host "check-deps: self-test 通过"
    exit 0
}

Test-ImportRules

$tmpdir = Join-Path $env:TEMP "ap-check-deps-$PID"
New-Item -ItemType Directory -Force $tmpdir | Out-Null
try {
    foreach ($name in @("ap-web", "ap-tui")) {
        $dir = "cmd/$name"
        $json = Join-Path $tmpdir "$name.json"
        $exe = Join-Path $tmpdir "$name.exe"
        & odin build $dir -out:$exe -export-dependencies:json -export-dependencies-file:$json | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Fail-Check "odin build $dir 失败"
            continue
        }
        $deps = Get-Content $json -Raw | ConvertFrom-Json
        foreach ($source in $deps.source_files) {
            if ($source -match '[\\/]ap-core[\\/]engine[\\/]') {
                Fail-Check "$dir 的编译文件里出现了 ap-core/engine/（agent 被链进前端）：$source"
            }
        }
    }
} finally {
    Remove-Item $tmpdir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:fail) {
    exit 1
}
Write-Host "check-deps: ok"
