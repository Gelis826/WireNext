param(
  [string]$InputHap = '',
  [string]$OutputHap = '',
  [string]$BundleName = 'dev.gelis.wglink',
  [string]$DeviceUdid = '454D55057494E05838360BCDEC9E7204D4243B6F3522A75B0153700000000000',
  [string]$ToolsRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools',
  [string]$JavaExe = 'C:\Users\GelisX\tools\jdk21\jdk-21.0.12.1+1\bin\java.exe'
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$SignLib = Join-Path $ToolsRoot 'sdk\default\openharmony\toolchains\lib'
$SignJar = Join-Path $SignLib 'hap-sign-tool.jar'
$OhKeystore = Join-Path $SignLib 'OpenHarmony.p12'
$ProfileCert = Join-Path $SignLib 'OpenHarmonyProfileDebug.pem'
$TemplateJson = Join-Path $SignLib 'UnsgnedDebugProfileTemplate.json'
$Keytool = Join-Path (Split-Path -Parent $JavaExe) 'keytool.exe'

if (-not $InputHap) {
  $InputHap = Join-Path $ProjectRoot 'entry\build\default\outputs\default\entry-default-unsigned.hap'
}
if (-not $OutputHap) {
  $OutputHap = Join-Path $ProjectRoot '.local\signing\wglink-emulator-debug-signed.hap'
}

$WorkDir = Join-Path $ProjectRoot '.local\signing'
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

# Export Root CA and App CA certs from SDK OpenHarmony.p12 (public SDK test keystore)
$RootCer = Join-Path $WorkDir 'oh-root.cer'
$SubCaCer = Join-Path $WorkDir 'oh-app-ca.cer'
$AppKeystore = Join-Path $WorkDir 'wglink-debug.p12'
$AppCertChain = Join-Path $WorkDir 'wglink-debug.cer'

if (-not (Test-Path $RootCer)) {
  & $Keytool -exportcert -rfc -alias "openharmony application root ca" -keystore $OhKeystore -storepass "123456" -file $RootCer | Out-Null
}
if (-not (Test-Path $SubCaCer)) {
  & $Keytool -exportcert -rfc -alias "openharmony application ca" -keystore $OhKeystore -storepass "123456" -file $SubCaCer | Out-Null
}

# Build our own debug app cert chained to OpenHarmony Application CA (stored only in .local/signing/)
if (-not (Test-Path $AppCertChain)) {
  Copy-Item -Force $OhKeystore $AppKeystore
  & $JavaExe -jar $SignJar generate-keypair `
    -keyAlias "wglink-debug-key" `
    -keyAlg "ECC" `
    -keySize "NIST-P-256" `
    -keystoreFile $AppKeystore `
    -keystorePwd "123456" `
    -keyPwd "123456"
  if ($LASTEXITCODE -ne 0) { throw "generate-keypair failed" }

  & $JavaExe -jar $SignJar generate-app-cert `
    -keyAlias "wglink-debug-key" `
    -keyPwd "123456" `
    -issuer "C=CN,O=OpenHarmony,OU=OpenHarmony Team,CN=OpenHarmony Application CA" `
    -issuerKeyAlias "openharmony application ca" `
    -issuerKeyPwd "123456" `
    -subject "C=CN,O=WgLink,OU=Dev,CN=WgLink Debug" `
    -validity "365" `
    -signAlg "SHA256withECDSA" `
    -rootCaCertFile $RootCer `
    -subCaCertFile $SubCaCer `
    -keystoreFile $AppKeystore `
    -keystorePwd "123456" `
    -outForm "certChain" `
    -outFile $AppCertChain
  if ($LASTEXITCODE -ne 0) { throw "generate-app-cert failed" }
}

# Extract leaf cert as development-certificate for debug profile
$certBlocks = [regex]::Matches((Get-Content -Raw $AppCertChain), '-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----')
$leafPem = $certBlocks[0].Value + "`n"

$tpl = Get-Content -Raw $TemplateJson | ConvertFrom-Json
$nowEpoch = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$tpl.validity.'not-before' = $nowEpoch - 86400
$tpl.validity.'not-after' = $nowEpoch + 315360000
$tpl.'bundle-info'.'bundle-name' = $BundleName
$tpl.'bundle-info'.'development-certificate' = $leafPem
$tpl.'debug-info'.'device-ids' = @($DeviceUdid)
$tpl.acls.'allowed-acls' = @()
$tpl.permissions.'restricted-permissions' = @()

$unsignedProfile = Join-Path $WorkDir 'unsigned-debug.json'
$signedProfile = Join-Path $WorkDir 'wglink-emulator-debug.p7b'
$tpl | ConvertTo-Json -Depth 10 | Set-Content -Encoding UTF8 $unsignedProfile

Write-Host "=== Signing debug profile (.p7b) ==="
& $JavaExe -jar $SignJar sign-profile `
  -keyAlias "openharmony application profile debug" `
  -signAlg "SHA256withECDSA" `
  -mode "localSign" `
  -profileCertFile $ProfileCert `
  -inFile $unsignedProfile `
  -keystoreFile $OhKeystore `
  -outFile $signedProfile `
  -keyPwd "123456" `
  -keystorePwd "123456"
if ($LASTEXITCODE -ne 0) { throw "sign-profile failed ($LASTEXITCODE)" }

Write-Host "=== Signing HAP ==="
& $JavaExe -jar $SignJar sign-app `
  -keyAlias "wglink-debug-key" `
  -signAlg "SHA256withECDSA" `
  -mode "localSign" `
  -appCertFile $AppCertChain `
  -profileFile $signedProfile `
  -inFile $InputHap `
  -keystoreFile $AppKeystore `
  -outFile $OutputHap `
  -keyPwd "123456" `
  -keystorePwd "123456"
if ($LASTEXITCODE -ne 0) { throw "sign-app failed ($LASTEXITCODE)" }

$sizeMB = [math]::Round((Get-Item $OutputHap).Length / 1MB, 2)
Write-Host "Signed emulator HAP ($sizeMB MB): $OutputHap"
