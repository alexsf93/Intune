<#
.SYNOPSIS
    DETECTION SCRIPT: Verificar WSL 2 y Ubuntu configurados correctamente

.DESCRIPTION
    Script de detección para Intune que verifica:
    1. Características de Windows (WSL + VirtualMachinePlatform)
    2. Usuario interactivo disponible
    3. Ubuntu registrado en WSL 2
    4. Usuario admininkoova configurado con sudo

.NOTES
    Name: Script Remediation - WSL - Instalar Ubuntu - Detection.ps1
    Version: 2.0.2
    Author: Alejandro Suárez (@alexsf93)
    Date: 2026-12-03
    Context: System, PowerShell 64-bit
#>

#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

# ============================================================================
# CONFIGURACIÓN Y FUNCIONES
# ============================================================================

$script:LogDir = "C:\ProgramData\Intune\RemediationLogs"
$script:LogFile = Join-Path $script:LogDir "WSL-Ubuntu-Detection.log"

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

function Test-WindowsFeature {
    param([string]$FeatureName)
    
    try {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction Stop
        return $feature.State -eq 'Enabled'
    }
    catch {
        Write-LogEntry "ERROR al verificar característica $FeatureName : $_" -Level 'ERROR'
        return $false
    }
}

function Get-InteractiveUser {
    try {
        $computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        return $computerSystem.UserName
    }
    catch {
        Write-LogEntry "ERROR al obtener usuario interactivo: $_" -Level 'ERROR'
        return $null
    }
}

function Get-UbuntuDistro {
    param([string]$UserSID)
    
    try {
        $lxssPath = "Registry::HKEY_USERS\$UserSID\Software\Microsoft\Windows\CurrentVersion\Lxss"
        
        if (-not (Test-Path $lxssPath)) {
            Write-LogEntry "Ruta LXSS no encontrada: $lxssPath" -Level 'WARN'
            return $null
        }
        
        $distro = Get-ChildItem -Path $lxssPath -ErrorAction SilentlyContinue | 
                  Where-Object { $_.GetValue('DistributionName') -eq 'Ubuntu' } | 
                  Select-Object -First 1
        
        return $distro
    }
    catch {
        Write-LogEntry "ERROR al buscar Ubuntu en registro: $_" -Level 'ERROR'
        return $null
    }
}

function Test-UbuntuUser {
    param([string]$UserName)
    
    $taskName = $null
    
    try {
        $wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
        if (-not (Test-Path $wsl)) {
            Write-LogEntry "wsl.exe no encontrado en $wsl" -Level 'WARN'
            return $false
        }
        
        $checkScript = {
            # Verificar que el usuario es admininkoova y sudo está en PATH
            & "$env:SystemRoot\System32\wsl.exe" --distribution Ubuntu --exec /bin/sh -c 'test $(id -un) = admininkoova && command -v sudo >/dev/null' 2>$null
            if ($LASTEXITCODE -ne 0) {
                exit 1
            }
            
            # Verificar que el usuario está en grupo sudo
            & "$env:SystemRoot\System32\wsl.exe" --distribution Ubuntu --exec /bin/sh -c 'id -nG admininkoova | grep -qw sudo' 2>$null
            exit $LASTEXITCODE
        }
        
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($checkScript.ToString()))
        $taskName = 'Inkoova-Detection-' + [guid]::NewGuid().ToString('N')
        
        $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                                          -Argument "-NoProfile -NonInteractive -EncodedCommand $encoded"
        $principal = New-ScheduledTaskPrincipal -UserId $UserName -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                                                 -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
        
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
        Write-LogEntry "Tarea programada registrada: $taskName"
        
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        Write-LogEntry "Tarea iniciada: $taskName"
        
        $deadline = (Get-Date).AddSeconds(90)
        $result = $false
        
        do {
            Start-Sleep -Seconds 2
            $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
            
            if ($info -and $info.LastRunTime.Year -gt 2000 -and $task.State -ne 'Running') {
                Write-LogEntry "Tarea completada. Estado: $($task.State), Resultado: $($info.LastTaskResult)"
                if ($info.LastTaskResult -eq 0) {
                    Write-LogEntry "Usuario Linux configurado correctamente"
                    $result = $true
                } else {
                    Write-LogEntry "Tarea retornó código de error: $($info.LastTaskResult)" -Level 'WARN'
                }
                break
            }
        } while ((Get-Date) -lt $deadline)
        
        if (-not $result) {
            Write-LogEntry "Tiempo de espera agotado para verificar usuario Linux" -Level 'WARN'
        }
        
        return $result
    }
    catch {
        Write-LogEntry "ERROR al verificar usuario Ubuntu: $_" -Level 'ERROR'
        return $false
    }
    finally {
        if ($taskName) {
            try {
                Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
                Write-LogEntry "Tarea programada eliminada: $taskName"
            }
            catch {
                Write-LogEntry "No se pudo eliminar tarea $taskName : $_" -Level 'WARN'
            }
        }
    }
}

# ============================================================================
# EJECUCIÓN PRINCIPAL
# ============================================================================

Initialize-Logging
Write-LogEntry "========================================" -Level 'INFO'
Write-LogEntry "INICIANDO DETECTION - WSL Ubuntu" -Level 'INFO'
Write-LogEntry "========================================" -Level 'INFO'

try {
    # Paso 1: Verificar características de Windows
    Write-LogEntry "PASO 1: Verificando características de Windows..." -Level 'INFO'
    
    $features = @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')
    $allEnabled = $true
    
    foreach ($feature in $features) {
        $isEnabled = Test-WindowsFeature -FeatureName $feature
        if ($isEnabled) {
            Write-LogEntry "   [OK] $($feature): HABILITADA"
        } else {
            Write-LogEntry "   [FALLO] $($feature): NO HABILITADA" -Level 'WARN'
            $allEnabled = $false
        }
    }
    
    if (-not $allEnabled) {
        Write-LogEntry "RESULTADO: FALLO (Paso 1) - Características no habilitadas" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    Write-LogEntry "[OK] Paso 1: OK - Todas las características habilitadas"
    
    # Paso 2: Obtener usuario interactivo
    Write-LogEntry "PASO 2: Buscando usuario interactivo..." -Level 'INFO'
    
    $userName = Get-InteractiveUser
    if (-not $userName) {
        Write-LogEntry "RESULTADO: FALLO (Paso 2) - No hay usuario interactivo" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    
    # Validar formato del usuario (local o Entra ID)
    if (-not ($userName -match '^[^\\]+\\[^\\]+$' -or $userName -match '@')) {
        Write-LogEntry "   [ADVERTENCIA] Formato de usuario inesperado: $userName" -Level 'WARN'
    }
    
    Write-LogEntry "   [OK] Usuario: $userName"
    Write-LogEntry "[OK] Paso 2: OK - Usuario interactivo encontrado"
    
    # Paso 3: Obtener SID del usuario
    Write-LogEntry "PASO 3: Traduciendo SID del usuario..." -Level 'INFO'
    
    $userSID = $null
    try {
        $userSID = ([System.Security.Principal.NTAccount]$userName).Translate([System.Security.Principal.SecurityIdentifier]).Value
        Write-LogEntry "   [OK] SID: $userSID"
        Write-LogEntry "[OK] Paso 3: OK - SID traducido correctamente"
    }
    catch {
        Write-LogEntry "RESULTADO: FALLO (Paso 3) - Error traduciendo SID: $_" -Level 'ERROR'
        Write-LogEntry "         Nombre de usuario: $userName" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    
    # Paso 4: Verificar Ubuntu en registro
    Write-LogEntry "PASO 4: Verificando Ubuntu en registro de usuario..." -Level 'INFO'
    
    $distro = Get-UbuntuDistro -UserSID $userSID
    if (-not $distro) {
        Write-LogEntry "RESULTADO: FALLO (Paso 4) - Ubuntu no registrado" -Level 'ERROR'
        Write-LogEntry "         SID: $userSID" -Level 'ERROR'
        Write-LogEntry "         Verifica que Ubuntu se instaló para este usuario específico." -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    
    Write-LogEntry "   [OK] Ubuntu encontrado: $($distro.Name)"
    Write-LogEntry "[OK] Paso 4: OK - Ubuntu registrado"
    
    # Paso 5: Verificar versión de WSL
    Write-LogEntry "PASO 5: Verificando versión de WSL..." -Level 'INFO'
    
    $wslVersion = $distro.GetValue('Version')
    if ($wslVersion -ne 2) {
        Write-LogEntry "   [FALLO] Versión WSL: $wslVersion (se requiere 2)" -Level 'WARN'
        Write-LogEntry "RESULTADO: FALLO (Paso 5) - Ubuntu no está en WSL 2" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    Write-LogEntry "   [OK] Versión WSL: $wslVersion"
    Write-LogEntry "[OK] Paso 5: OK - WSL 2 configurado"
    
    # Paso 6: Verificar usuario admininkoova y sudo
    Write-LogEntry "PASO 6: Verificando usuario admininkoova y sudo..." -Level 'INFO'
    
    $userConfigured = Test-UbuntuUser -UserName $userName
    if (-not $userConfigured) {
        Write-LogEntry "RESULTADO: FALLO (Paso 6) - Usuario admininkoova no configurado" -Level 'ERROR'
        Write-Output "FAIL"
        exit 1
    }
    Write-LogEntry "   [OK] Usuario admininkoova configurado con sudo"
    Write-LogEntry "[OK] Paso 6: OK - Usuario Linux verificado"
    
    # Resultado exitoso
    Write-LogEntry "========================================" -Level 'INFO'
    Write-LogEntry "[OK] RESULTADO EXITOSO" -Level 'INFO'
    Write-LogEntry "WSL 2 y Ubuntu configurados correctamente" -Level 'INFO'
    Write-LogEntry "========================================" -Level 'INFO'
    Write-Output "OK"
    exit 0
}
catch {
    Write-LogEntry "========================================" -Level 'ERROR'
    Write-LogEntry "[FALLO] EXCEPCIÓN NO CONTROLADA" -Level 'ERROR'
    Write-LogEntry "Mensaje: $($_.Exception.Message)" -Level 'ERROR'
    Write-LogEntry "Stack: $($_.ScriptStackTrace)" -Level 'ERROR'
    Write-LogEntry "========================================" -Level 'ERROR'
    Write-Output "FAIL"
    exit 1
}
finally {
    Write-LogEntry "FIN DE DETECTION" -Level 'INFO'
}
