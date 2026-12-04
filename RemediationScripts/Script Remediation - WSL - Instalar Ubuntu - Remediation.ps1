<#
.SYNOPSIS
    REMEDIATION SCRIPT: Instalar y configurar WSL 2 con Ubuntu

.DESCRIPTION
    Script de remediación para Intune que:
    1. Habilita características de Windows (WSL + VirtualMachinePlatform)
    2. Instala WSL 2
    3. Instala Ubuntu en la sesión del usuario interactivo
    4. Configura usuario admininkoova con sudo

.NOTES
    Name: Script Remediation - WSL - Instalar Ubuntu - Remediation.ps1
    Version: 2.0.2
    Author: Alejandro Suárez (@alexsf93)
    Date: 2026-12-03
    Context: System, PowerShell 64-bit
#>

#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

# ============================================================================
# CONFIGURACIÓN Y VARIABLES GLOBALES
# ============================================================================

$script:LogDir = "C:\ProgramData\Intune\RemediationLogs"
$script:LogFile = Join-Path $script:LogDir "WSL-Ubuntu-Remediation.log"
$script:TaskName = $null
$script:WSLPath = Join-Path $env:SystemRoot 'System32\wsl.exe'

# ============================================================================
# FUNCIONES DE LOGGING Y UTILIDAD
# ============================================================================

function Initialize-Logging {
    try {
        if (-not (Test-Path $script:LogDir)) {
            $null = New-Item -Path $script:LogDir -ItemType Directory -Force
        }
    }
    catch {
        Write-Error "No se pudo crear directorio de logs: $_"
        exit 1
    }
}

function Write-LogEntry {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,
        
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
    $prefix = "[$timestamp] [$Level]"
    $entry = "$prefix $Message"
    
    try {
        Add-Content -Path $script:LogFile -Value $entry -ErrorAction Stop
    }
    catch {
        Write-Error "Error escribiendo en log: $_"
    }
}

function Assert-Admin {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]'Administrator')
    $is64Bit = [Environment]::Is64BitProcess
    
    Write-LogEntry "Validación inicial - Admin: $isAdmin, 64-bit: $is64Bit"
    
    if (-not $isAdmin -or -not $is64Bit) {
        $msg = if (-not $isAdmin) { "No tiene permisos de administrador" } else { "PowerShell no es 64-bit" }
        Write-LogEntry "RESULTADO: FALLO - $msg" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    
    Write-LogEntry "[OK] Validación OK - Admin + 64-bit"
}

function Test-WindowsFeature {
    param([string]$FeatureName)
    
    try {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction Stop
        Write-LogEntry "   Característica $FeatureName : Estado = $($feature.State)"
        return $feature.State
    }
    catch {
        Write-LogEntry "ERROR al verificar $FeatureName : $_" -Level 'ERROR'
        return 'Unknown'
    }
}

function Enable-WindowsFeatures {
    param([string[]]$Features)
    
    Write-LogEntry "PASO 1: Habilitando características de Windows..." -Level 'INFO'
    
    $restartNeeded = $false
    
    foreach ($feature in $Features) {
        $state = Test-WindowsFeature -FeatureName $feature
        
        if ($state -eq 'Enabled') {
            Write-LogEntry "   [OK] $($feature): Ya estaba habilitada"
            continue
        }
        
        if ($state -eq 'EnablePending') {
            Write-LogEntry "   [ADVERTENCIA] $($feature): Pendiente (se requiere reinicio)" -Level 'WARN'
            $restartNeeded = $true
            continue
        }
        
        Write-LogEntry "   Habilitando $feature..."
        try {
            $result = Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart -ErrorAction Stop
            Write-LogEntry "   [OK] $($feature): Habilitada (RestartNeeded: $($result.RestartNeeded))"
            if ($result.RestartNeeded) { $restartNeeded = $true }
        }
        catch {
            Write-LogEntry "   [FALLO] Error al habilitar $feature : $_" -Level 'ERROR'
            throw
        }
    }
    
    if ($restartNeeded) {
        Write-LogEntry "RESULTADO: REINICIO REQUERIDO (Paso 1)" -Level 'WARN'
        Write-Output "FAIL"
        exit 1
    }
    
    Write-LogEntry "[OK] Paso 1: OK - Todas las características habilitadas"
}

function Invoke-WSLCommand {
    param([string[]]$Arguments)

    $ErrorActionPreference = 'Continue'
    $output = & $script:WSLPath @Arguments 2>&1
    return [PSCustomObject]@{
        Output = ($output | ForEach-Object { "$_" }) -join ' '
        ExitCode = $LASTEXITCODE
    }
}

function Assert-WSLInstalled {
    Write-LogEntry "PASO 2: Verificando WSL..." -Level 'INFO'
    
    if (-not (Test-Path $script:WSLPath)) {
        Write-LogEntry "   [FALLO] Ejecutable wsl.exe no encontrado en: $($script:WSLPath)" -Level 'ERROR'
        Write-LogEntry "RESULTADO: FALLO (Paso 2) - WSL no accesible" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    Write-LogEntry "   [OK] Ejecutable wsl.exe encontrado"
    
    # Verificar versión
    try {
        $versionResult = Invoke-WSLCommand -Arguments @('--version')
        Write-LogEntry "   wsl --version output: $($versionResult.Output) (exitCode: $($versionResult.ExitCode))"
        
        if ($versionResult.ExitCode -ne 0) {
            Write-LogEntry "   [ADVERTENCIA] WSL --version falló (código: $($versionResult.ExitCode))" -Level 'WARN'
            Write-LogEntry "   Intentando actualizar WSL..."

            $updateResult = Invoke-WSLCommand -Arguments @('--update')
            Write-LogEntry "   wsl --update output: $($updateResult.Output) (exitCode: $($updateResult.ExitCode))"

            if ($updateResult.ExitCode -eq 3010) {
                Write-LogEntry "RESULTADO: REINICIO REQUERIDO (Paso 2)" -Level 'WARN'
                Write-Output "FAIL"
                exit 1
            }

            if ($updateResult.ExitCode -ne 0) {
                Write-LogEntry "   [ADVERTENCIA] Error al actualizar WSL (código: $($updateResult.ExitCode)). Intentando instalar WSL..." -Level 'WARN'
                $installResult = Invoke-WSLCommand -Arguments @('--install', '--no-distribution', '--web-download')
                Write-LogEntry "   wsl --install output: $($installResult.Output) (exitCode: $($installResult.ExitCode))"
            
                if ($installResult.ExitCode -eq 3010 -or $installResult.Output -match 'reinicio|restart|reboot') {
                    Write-LogEntry "RESULTADO: REINICIO REQUERIDO (Paso 2)" -Level 'WARN'
                    Write-Output "FAIL"
                    exit 1
                }

                if ($installResult.ExitCode -ne 0) {
                    Write-LogEntry "   [FALLO] Error en descarga/instalación WSL (código: $($installResult.ExitCode))" -Level 'ERROR'
                    Write-LogEntry "RESULTADO: FALLO (Paso 2) - No se pudo actualizar ni instalar WSL" -Level 'ERROR'
                    Write-Output "FAIL"
                    exit 1
                }
            }
            
            # Verificar nuevamente
            Start-Sleep -Seconds 2
            $versionResult = Invoke-WSLCommand -Arguments @('--version')
            Write-LogEntry "   wsl --version (reintento): $($versionResult.Output) (exitCode: $($versionResult.ExitCode))"
            
            if ($versionResult.ExitCode -ne 0) {
                Write-LogEntry "   [FALLO] WSL aún no funciona; comprueba el error y si requiere reinicio" -Level 'ERROR'
                Write-LogEntry "RESULTADO: FALLO (Paso 2) - WSL no disponible tras actualización o instalación" -Level 'ERROR'
                Write-Output "FAIL"
                exit 1
            }
        }
        
        Write-LogEntry "   [OK] WSL instalado y funcionando: $($versionResult.Output)"
        Write-LogEntry "[OK] Paso 2: OK - WSL verificado"
    }
    catch {
        Write-LogEntry "   [FALLO] Exception en verificación WSL: $_" -Level 'ERROR'
        Write-LogEntry "RESULTADO: FALLO (Paso 2) - Exception en WSL" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
}

function Get-InteractiveUser {
    Write-LogEntry "PASO 3: Obteniendo usuario interactivo..." -Level 'INFO'
    
    try {
        $computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $userName = $computerSystem.UserName
        
        if (-not $userName) {
            Write-LogEntry "   [ADVERTENCIA] No hay usuario interactivo" -Level 'WARN'
            Write-LogEntry "RESULTADO: FALLO (Paso 3) - Se reintentará cuando haya usuario" -Level 'WARN'
            Write-Output "FAIL"
            exit 1
        }
        
        Write-LogEntry "   [OK] Usuario interactivo: $userName"
        Write-LogEntry "[OK] Paso 3: OK - Usuario obtenido"
        
        return $userName
    }
    catch {
        Write-LogEntry "   [FALLO] Error al obtener usuario interactivo: $_" -Level 'ERROR'
        Write-LogEntry "RESULTADO: FALLO (Paso 3) - Exception" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
}

function Get-UserSID {
    param([string]$UserName)
    
    try {
        $userSID = ([System.Security.Principal.NTAccount]$UserName).Translate([System.Security.Principal.SecurityIdentifier]).Value
        Write-LogEntry "   [OK] SID del usuario: $userSID"
        return $userSID
    }
    catch {
        Write-LogEntry "   [FALLO] Error al traducir SID: $_" -Level 'ERROR'
        Write-LogEntry "RESULTADO: FALLO (Paso 3) - No se pudo traducir SID" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
}

function Install-UbuntuForUser {
    param([string]$UserName)
    
    Write-LogEntry "PASO 4: Instalando Ubuntu para $UserName..." -Level 'INFO'
    
    # Script PowerShell que se ejecutará en contexto del usuario
    $installScript = {
        $wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
        $logDir = "C:\ProgramData\Intune\RemediationLogs"
        $logFile = Join-Path $logDir "WSL-Ubuntu-Remediation.log"
        
        function LogInstall { 
            param([string]$Msg)
            $timestamp = Get-Date -Format "HH:mm:ss.fff"
            Add-Content -Path $logFile -Value "   [INSTALL:$timestamp] $Msg" -ErrorAction SilentlyContinue 
        }
        
        $ErrorActionPreference = 'Continue'
        
        # Verificar distribuciones existentes
        LogInstall "Verificando Ubuntu en registro..."
        $lxssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        
        if (-not (Test-Path $lxssPath)) {
            LogInstall "Ruta LXSS no existe, se creará durante instalación"
        }
        
        $distro = Get-ChildItem -Path $lxssPath -ErrorAction SilentlyContinue | 
                  Where-Object { $_.GetValue('DistributionName') -eq 'Ubuntu' } | 
                  Select-Object -First 1
        
        if ($distro) {
            LogInstall "Ubuntu ya está registrado. Verificando versión..."
            $version = $distro.GetValue('Version')
            if ($version -eq 2) {
                LogInstall "Ubuntu en WSL 2. Continuando..."
            } else {
                LogInstall "ERROR: Ubuntu está en WSL $version (se requiere 2)"
                exit 14
            }
        } else {
            LogInstall "Ubuntu no encontrado. Configurando WSL 2 por defecto..."
            & $wsl --set-default-version 2 2>&1 | ForEach-Object { LogInstall "set-default: $_" }
            if ($LASTEXITCODE -ne 0) {
                LogInstall "ERROR en set-default-version (código: $LASTEXITCODE)"
                exit 14
            }
            
            LogInstall "Descargando e instalando Ubuntu..."
            & $wsl --install --distribution Ubuntu --no-launch --web-download 2>&1 | ForEach-Object { LogInstall "install: $_" }
            if ($LASTEXITCODE -ne 0) {
                LogInstall "ERROR en install Ubuntu (código: $LASTEXITCODE)"
                exit 10
            }
            
            LogInstall "Verificando registro tras instalación..."
            Start-Sleep -Seconds 2
            $distro = Get-ChildItem -Path $lxssPath -ErrorAction SilentlyContinue | 
                      Where-Object { $_.GetValue('DistributionName') -eq 'Ubuntu' } | 
                      Select-Object -First 1
            
            if (-not $distro) {
                LogInstall "ERROR: Ubuntu no encontrado en registro tras instalación"
                exit 14
            }
        }
        
        # Verificar versión final
        $version = $distro.GetValue('Version')
        if ($version -ne 2) {
            LogInstall "ERROR: Ubuntu está en WSL $version (se requiere 2)"
            exit 14
        }
        
        # Configurar usuario Linux
        LogInstall "Configurando usuario admininkoova..."
        $linuxScript = @'
set -eu
export DEBIAN_FRONTEND=noninteractive

echo 'Verificando sudo...' >&2
if ! command -v sudo >/dev/null 2>&1; then
    echo 'Instalando sudo...' >&2
    apt-get update >/dev/null 2>&1 || true
    apt-get install -y sudo >/dev/null 2>&1 || true
fi

echo 'Creando usuario admininkoova...' >&2
if ! id admininkoova >/dev/null 2>&1; then
    useradd -m -s /bin/bash admininkoova
fi

echo 'Configurando sudo...' >&2
usermod -aG sudo admininkoova

echo 'Configurando /etc/wsl.conf...' >&2
mkdir -p /etc
cat > /etc/wsl.conf.tmp <<'EOF'
[user]
default=admininkoova
EOF

if [ -f /etc/wsl.conf ]; then
    # Preservar secciones distintas de [user] sin conservar claves antiguas de usuario.
    awk '
        /^\[/ {
            if ($0 == "[user]") {
                skip = 1
            } else {
                skip = 0
                print
            }
            next
        }
        !skip { print }
    ' /etc/wsl.conf >> /etc/wsl.conf.tmp
fi

mv /etc/wsl.conf.tmp /etc/wsl.conf

echo 'Configuración completada' >&2
'@

        ($linuxScript.Replace("`r`n", "`n") + "`nexit 0`n") | & $wsl --distribution Ubuntu --user root --exec /bin/sh -s 2>&1 | ForEach-Object { LogInstall "linux: $_" }
        if ($LASTEXITCODE -ne 0) {
            LogInstall "ERROR en configuración Linux (código: $LASTEXITCODE)"
            exit 11
        }
        
        LogInstall "Reiniciando Ubuntu..."
        & $wsl --terminate Ubuntu 2>&1 | ForEach-Object { LogInstall "terminate: $_" }
        if ($LASTEXITCODE -ne 0) {
            LogInstall "WARNING en reinicio (código: $LASTEXITCODE)"
        }
        
        LogInstall "Verificando configuración final..."
        Start-Sleep -Seconds 2
        & $wsl --distribution Ubuntu --exec /bin/sh -c 'test $(id -un) = admininkoova && command -v sudo >/dev/null && id -nG admininkoova | grep -qw sudo' 2>&1 | ForEach-Object { LogInstall "verify: $_" }
        if ($LASTEXITCODE -ne 0) {
            LogInstall "ERROR en verificación final (código: $LASTEXITCODE)"
            exit 13
        }
        
        LogInstall "[OK] Instalación completada exitosamente"
        exit 0
    }
    
    # Codificar script en base64
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($installScript.ToString()))
    $script:TaskName = 'Inkoova-WSL-Install-' + [guid]::NewGuid().ToString('N')
    
    Write-LogEntry "   Creando tarea programada: $($script:TaskName)"
    
    try {
        $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                                          -Argument "-NoProfile -NonInteractive -EncodedCommand $encoded"
        $principal = New-ScheduledTaskPrincipal -UserId $UserName -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                                                 -ExecutionTimeLimit (New-TimeSpan -Minutes 25)
        
        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Principal $principal `
                               -Settings $settings -ErrorAction Stop | Out-Null
        Write-LogEntry "   [OK] Tarea registrada: $($script:TaskName)"
        
        Start-ScheduledTask -TaskName $script:TaskName -ErrorAction Stop
        Write-LogEntry "   [OK] Tarea iniciada"
        
        # Monitorear ejecución
        Write-LogEntry "   Monitoreando instalación (máx 20 minutos)..."
        $deadline = (Get-Date).AddMinutes(20)
        $lastLog = 0
        $taskStarted = $false
        
        do {
            Start-Sleep -Seconds 3
            $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
            $info = Get-ScheduledTaskInfo -TaskName $script:TaskName -ErrorAction SilentlyContinue
            
            if ($info -and $info.LastRunTime.Year -gt 2000) {
                $taskStarted = $true
            }
            
            # Log cada 30 segundos
            if (([datetime]::Now - [datetime]::FromFileTime(0)).TotalSeconds - $lastLog -gt 30) {
                if ($taskStarted) {
                    $taskState = if ($task) { $task.State } else { 'Unknown' }
                    Write-LogEntry "   Estado: $taskState, Resultado: $($info.LastTaskResult), Última ejecución: $($info.LastRunTime)"
                } else {
                    $taskState = if ($task) { $task.State } else { 'No encontrada' }
                    Write-LogEntry "   Esperando inicio de tarea... Estado: $taskState"
                }
                $lastLog = ([datetime]::Now - [datetime]::FromFileTime(0)).TotalSeconds
            }
            
            if ($task -and $info -and $info.LastRunTime.Year -gt 2000 -and $task.State -ne 'Running' -and $info.LastTaskResult -ne 267009) {
                Write-LogEntry "   Tarea completada"
                break
            }
        } while ((Get-Date) -lt $deadline)
        
        # Verificar resultado
        if (-not $info) {
            Write-LogEntry "   [FALLO] No se pudo consultar estado de tarea" -Level 'ERROR'
            Write-LogEntry "RESULTADO: FALLO (Paso 4) - Tarea no consultable" -Level 'ERROR'
            Write-Output "FAIL"
            exit 1
        }
        
        if ($info.LastRunTime.Year -le 2000) {
            Write-LogEntry "   [FALLO] Tarea no llegó a ejecutarse (no hay LastRunTime válida)" -Level 'ERROR'
            Write-LogEntry "RESULTADO: FALLO (Paso 4) - Tarea no ejecutada" -Level 'ERROR'
            Write-Output "FAIL"
            exit 1
        }
        
        if ($task -and $task.State -eq 'Running') {
            Write-LogEntry "   [FALLO] Tarea aún en ejecución tras 20 minutos" -Level 'ERROR'
            Write-LogEntry "RESULTADO: FALLO (Paso 4) - Timeout en instalación" -Level 'ERROR'
            Write-Output "FAIL"
            exit 1
        }
        
        if ($info.LastTaskResult -ne 0) {
            $errorMap = @{
                '10' = "descarga de Ubuntu"
                '11' = "configuración Linux"
                '12' = "reinicio de Ubuntu"
                '13' = "verificación final"
                '14' = "WSL 2 no disponible"
            }
            $taskResult = [string]$info.LastTaskResult
            if ($errorMap.ContainsKey($taskResult)) {
                $errorDesc = $errorMap[$taskResult]
            } else {
                $errorDesc = "desconocido"
            }
            
            Write-LogEntry "   [FALLO] Instalación falló: Error en $errorDesc (código: $($info.LastTaskResult))" -Level 'ERROR'
            Write-LogEntry "RESULTADO: FALLO (Paso 4) - Error en instalación (código: $($info.LastTaskResult))" -Level 'ERROR'
            Write-Output "FAIL"
            exit 1
        }
        
        Write-LogEntry "   [OK] Instalación completada exitosamente"
        Write-LogEntry "[OK] Paso 4: OK - Ubuntu instalado y configurado"
    }
    catch {
        Write-LogEntry "   [FALLO] Exception en instalación: $_" -Level 'ERROR'
        Write-LogEntry "RESULTADO: FALLO (Paso 4) - Exception" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
}

# ============================================================================
# EJECUCIÓN PRINCIPAL
# ============================================================================

Initialize-Logging
Write-LogEntry "========================================" -Level 'INFO'
Write-LogEntry "INICIANDO REMEDIATION - WSL Ubuntu" -Level 'INFO'
Write-LogEntry "========================================" -Level 'INFO'

try {
    Assert-Admin
    Enable-WindowsFeatures -Features @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')
    Assert-WSLInstalled
    
    $userName = Get-InteractiveUser
    $null = Get-UserSID -UserName $userName
    
    Install-UbuntuForUser -UserName $userName
    
    # Éxito
    Write-LogEntry "========================================" -Level 'INFO'
    Write-LogEntry "[OK] RESULTADO EXITOSO" -Level 'INFO'
    Write-LogEntry "WSL 2 y Ubuntu instalados correctamente" -Level 'INFO'
    Write-LogEntry "Usuario Linux: admininkoova" -Level 'INFO'
    Write-LogEntry "========================================" -Level 'INFO'
    Write-Output "OK"
    exit 0
}
catch {
    Write-LogEntry "========================================" -Level 'ERROR'
    Write-LogEntry "[FALLO] EXCEPCIÓN NO CONTROLADA" -Level 'ERROR'
    Write-LogEntry "Mensaje: $($_.Exception.Message)" -Level 'ERROR'
    Write-LogEntry "Tipo: $($_.Exception.GetType().FullName)" -Level 'ERROR'
    Write-LogEntry "Stack: $($_.ScriptStackTrace)" -Level 'ERROR'
    Write-LogEntry "========================================" -Level 'ERROR'
    Write-Output "FAIL"
    exit 1
}
finally {
    # Limpiar tarea programada
    if ($script:TaskName) {
        try {
            Write-LogEntry "Limpiando tarea programada: $($script:TaskName)"
            Stop-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
            Write-LogEntry "[OK] Tarea eliminada"
        }
        catch {
            Write-LogEntry "No se pudo eliminar tarea: $_" -Level 'WARN'
        }
    }
    Write-LogEntry "FIN DE REMEDIATION" -Level 'INFO'
}
