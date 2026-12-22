# Compila a termarchy-rdp.dll da janela "Desktop" (src/apprt/win32/rdp.zig) para Windows ARM64, com o
# Visual Studio (o mais recente instalado): o núcleo do FreeRDP 3 (winpr, libfreerdp e a parte comum do cliente, só com os
# canais que a janela usa) ligado estaticamente com termarchy_rdp.c, como a libtermarchy-rdp.so do
# Termarchy para Android. O OpenSSL e o FFmpeg (só o libavcodec, para o H.264) vêm do vcpkg; o
# FFmpeg fica em DLLs ao lado (arm64-windows-termarchy.cmake).
#
#   build.ps1 -OutDir <pasta das DLLs> -WorkDir <pasta de trabalho>
#
# Põe em OutDir a termarchy-rdp.dll, as DLLs do FFmpeg e, em OutDir\licenses\termarchy-rdp, os
# avisos das licenças. VCPKG_BINARY_SOURCES, se definido, é a cache dos pacotes do vcpkg.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$OutDir,
    [Parameter(Mandatory = $true)] [string]$WorkDir
)
$ErrorActionPreference = "Stop"

$FreeRdpVersion = "3.35.0"
# a etiqueta 2026.10.16 do vcpkg (o mesmo commit que o builtin-baseline do vcpkg.json)
$VcpkgCommit = "9eec002df1cd109f8f104cd966a763daf9751489"
$Triplet = "arm64-windows-termarchy"

$here = $PSScriptRoot
New-Item -ItemType Directory -Force -Path $WorkDir, $OutDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path
$OutDir = (Resolve-Path $OutDir).Path

function Invoke-Checked {
    param([string]$Program, [string[]]$Arguments)
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program $($Arguments -join ' ') saiu com $LASTEXITCODE" }
}

# 1. O vcpkg, nesse commit.
$vcpkgRoot = Join-Path $WorkDir "vcpkg"
if (-not (Test-Path (Join-Path $vcpkgRoot "vcpkg.exe"))) {
    New-Item -ItemType Directory -Force -Path $vcpkgRoot | Out-Null
    Invoke-Checked git @("-C", $vcpkgRoot, "init", "--quiet")
    Invoke-Checked git @("-C", $vcpkgRoot, "fetch", "--quiet", "--depth", "1", "https://github.com/microsoft/vcpkg.git", $VcpkgCommit)
    Invoke-Checked git @("-C", $vcpkgRoot, "checkout", "--quiet", "FETCH_HEAD")
    Invoke-Checked (Join-Path $vcpkgRoot "bootstrap-vcpkg.bat") @("-disableMetrics")
}

# 2. O OpenSSL e o FFmpeg.
$installRoot = Join-Path $WorkDir "installed"
Invoke-Checked (Join-Path $vcpkgRoot "vcpkg.exe") @(
    "install", "--x-manifest-root=$here", "--x-install-root=$installRoot",
    "--overlay-triplets=$here", "--triplet=$Triplet",
    "--clean-after-build", "--disable-metrics"
)
$deps = Join-Path $installRoot $Triplet
# o CMake do vcpkg, que conhece o Visual Studio com que o vcpkg acabou de compilar
$cmake = (& (Join-Path $vcpkgRoot "vcpkg.exe") fetch cmake --x-stderr-status | Select-Object -Last 1).Trim()
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $cmake)) { throw "vcpkg fetch cmake falhou" }
& $cmake --version

# 3. O FreeRDP, sem o cliente gráfico nem o servidor; canais: o dos canais dinâmicos, o do pipeline
# gráfico, o do controlo do ecrã, o rdpdr (sem dispositivos: o FreeRDP 3 exige-o com a deteção
# automática da rede, que o KRdp usa) e o rdpsnd, que o FreeRDP junta sempre ao rdpdr.
$freerdpSrc = Join-Path $WorkDir "FreeRDP-$FreeRdpVersion"
if (-not (Test-Path (Join-Path $freerdpSrc "CMakeLists.txt"))) {
    Invoke-Checked git @("clone", "--quiet", "--depth", "1", "--branch", $FreeRdpVersion, "https://github.com/FreeRDP/FreeRDP.git", $freerdpSrc)
}
$channelsOff = @()
foreach ($options in Get-ChildItem -Path (Join-Path $freerdpSrc "channels") -Filter ChannelOptions.cmake -Recurse -Depth 1) {
    $name = $options.Directory.Name
    if ($name -notin @("drdynvc", "rdpgfx", "disp", "rdpdr", "rdpsnd")) {
        $channelsOff += "-DCHANNEL_$($name.ToUpperInvariant()):BOOL=OFF"
    }
}
$freerdpPrefix = Join-Path $WorkDir "freerdp-prefix"
# o gerador por omissão do CMake é o Visual Studio mais recente instalado
$common = @("-A", "ARM64", "-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded")
Invoke-Checked $cmake (@("-S", $freerdpSrc, "-B", (Join-Path $WorkDir "freerdp-build")) + $common + @(
    "-DCMAKE_INSTALL_PREFIX=$freerdpPrefix", "-DCMAKE_PREFIX_PATH=$deps",
    "-DOPENSSL_ROOT_DIR=$deps", "-DOPENSSL_USE_STATIC_LIBS=ON", "-DOPENSSL_MSVC_STATIC_RT=ON",
    "-DBUILD_SHARED_LIBS=OFF", "-DWITH_OPENSSL=ON",
    "-DWITH_FFMPEG=ON", "-DWITH_VIDEO_FFMPEG=ON", "-DWITH_DSP_FFMPEG=OFF", "-DWITH_FFMPEG_HWACCEL=OFF",
    "-DWITH_SWSCALE=OFF", "-DWITH_MEDIA_FOUNDATION=OFF", "-DWITH_OPENH264=OFF",
    "-DWITH_INTERNAL_RC4=ON", "-DWITH_INTERNAL_MD4=ON", "-DWITH_INTERNAL_MD5=ON",
    "-DWITH_CLIENT_COMMON=ON", "-DWITH_CLIENT=OFF", "-DWITH_CLIENT_SDL=OFF", "-DWITH_CHANNELS=ON",
    "-DWITH_SERVER=OFF", "-DWITH_SAMPLE=OFF", "-DWITH_PROXY=OFF", "-DWITH_SHADOW=OFF", "-DWITH_PLATFORM_SERVER=OFF",
    "-DWITH_MANPAGES=OFF", "-DWITH_WINPR_TOOLS=OFF", "-DWITH_OPUS=OFF",
    "-DWITH_CJSON_REQUIRED=OFF", "-DWITH_JSONC_REQUIRED=OFF", "-DWITH_JSON_DISABLED=ON", "-DWITH_URIPARSER=OFF",
    "-DWITH_KRB5=OFF", "-DWITH_PCSC=OFF", "-DWITH_SMARTCARD_EMULATE=OFF",
    "-DWITH_JPEG=OFF", "-DWINPR_UTILS_IMAGE_PNG=OFF", "-DWINPR_UTILS_IMAGE_WEBP=OFF", "-DWINPR_UTILS_IMAGE_JPEG=OFF",
    "-DWITH_CAIRO=OFF", "-DWITH_FUSE=OFF", "-DWITH_CCACHE=OFF", "-DWITH_CLANG_FORMAT=OFF",
    "-DWITH_VERBOSE_WINPR_ASSERT=OFF", "-DWITH_DEBUG_ALL=OFF", "-DBUILD_TESTING=OFF",
    "-DWITHOUT_FREERDP_3x_DEPRECATED=ON", "-DWITHOUT_WINPR_3x_DEPRECATED=ON"
) + $channelsOff)
Invoke-Checked $cmake @("--build", (Join-Path $WorkDir "freerdp-build"), "--config", "Release", "--parallel")
Invoke-Checked $cmake @("--install", (Join-Path $WorkDir "freerdp-build"), "--config", "Release")

# 4. A DLL.
$bridgeBuild = Join-Path $WorkDir "bridge-build"
Invoke-Checked $cmake (@("-S", $here, "-B", $bridgeBuild) + $common + @(
    "-DCMAKE_PREFIX_PATH=$freerdpPrefix;$deps", "-DOPENSSL_ROOT_DIR=$deps",
    "-DOPENSSL_USE_STATIC_LIBS=ON", "-DOPENSSL_MSVC_STATIC_RT=ON"
))
Invoke-Checked $cmake @("--build", $bridgeBuild, "--config", "Release")

Copy-Item -Force (Join-Path $bridgeBuild "Release\termarchy-rdp.dll") $OutDir
foreach ($dll in Get-ChildItem -Path (Join-Path $deps "bin") -Filter "av*.dll") {
    Copy-Item -Force $dll.FullName $OutDir
}

# Os avisos das licenças do que vai nas DLLs.
$licenses = Join-Path $OutDir "licenses\termarchy-rdp"
New-Item -ItemType Directory -Force -Path $licenses | Out-Null
Copy-Item -Force (Join-Path $freerdpSrc "LICENSE") (Join-Path $licenses "FreeRDP-LICENSE.txt")
Copy-Item -Force (Join-Path $deps "share\openssl\copyright") (Join-Path $licenses "OpenSSL-LICENSE.txt")
Copy-Item -Force (Join-Path $deps "share\ffmpeg\copyright") (Join-Path $licenses "FFmpeg-LICENSE.txt")
@"
termarchy-rdp.dll contains FreeRDP $FreeRdpVersion (https://www.freerdp.com) and OpenSSL (https://www.openssl.org),
both under the Apache License 2.0, built from unmodified sources. The av*.dll files are FFmpeg's libavcodec and
libavutil (https://ffmpeg.org) under the GNU Lesser General Public License 2.1 or later, built from unmodified sources
by vcpkg; they can be replaced by any compatible build.
"@ | Set-Content -Encoding utf8 (Join-Path $licenses "README.txt")

Get-ChildItem $OutDir -Filter *.dll | ForEach-Object { Write-Host "$($_.Name) $($_.Length)" }
