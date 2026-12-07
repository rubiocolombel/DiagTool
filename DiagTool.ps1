#Requires -Version 5.1
<#
.SYNOPSIS
    DiagTool N1/N2 - Outil de diagnostic poste Windows avec interface graphique (WPF).

.DESCRIPTION
    - Bilan de santé instantané (uptime, disque, mémoire, réseau, domaine, sécurité, redémarrage)
    - Une cinquantaine d'actions de diagnostic N1/N2 classées par catégorie
    - Réparations courantes (DNS, IP, Winsock, spouleur, SFC, DISM, Windows Update...)
    - Lancement rapide des consoles d'administration
    - Rapport HTML complet exportable
    Les actions s'exécutent en arrière-plan : l'interface reste réactive et peut être interrompue.

.NOTES
    Auteur  : Rudy Colombel
    Version : 2.0
    Compatible Windows PowerShell 5.1 et PowerShell 7+ (Windows 10 / 11 / Server 2016+)
    Lancement conseillé : Lancer_DiagTool.bat (contourne la stratégie d'exécution et masque la console)
#>

param()

$AppVersion = '2.0'

# --- WPF exige un thread STA : relance si nécessaire ------------------------------------------
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    if ($PSCommandPath) {
        Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
    }
    else { Write-Error 'Cet outil doit être lancé en mode STA (powershell.exe -STA).' }
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# =================================================================================================
#  FONCTIONS DE DIAGNOSTIC
#  Ce bloc est injecté dans chaque runspace d'arrière-plan (et chargé aussi dans l'interface).
# =================================================================================================
$Helpers = {
    $ErrorActionPreference = 'Continue'
    $ProgressPreference    = 'SilentlyContinue'
    if ($PSStyle) { $PSStyle.OutputRendering = 'PlainText' }

    # ---------- Mise en forme ----------
    function Out-Table {
        param([Parameter(ValueFromPipeline = $true)]$InputObject)
        begin   { $items = New-Object System.Collections.Generic.List[object] }
        process { if ($null -ne $InputObject) { $items.Add($InputObject) } }
        end {
            if ($items.Count -eq 0) { return '  (aucun élément)' }
            (($items | Format-Table -AutoSize -Wrap | Out-String -Width 230) -replace '^(\r?\n)+', '').TrimEnd()
        }
    }

    function Out-List {
        param([Parameter(ValueFromPipeline = $true)]$InputObject)
        begin   { $items = New-Object System.Collections.Generic.List[object] }
        process { if ($null -ne $InputObject) { $items.Add($InputObject) } }
        end {
            if ($items.Count -eq 0) { return '  (aucun élément)' }
            (($items | Format-List | Out-String -Width 230) -replace '^(\r?\n)+', '').TrimEnd()
        }
    }

    function Write-Section { param([string]$Title) ''; "--- $Title ---" }

    function Write-Check {
        param([bool]$Ok, [string]$Label, [string]$Detail = '')
        $tag = if ($Ok) { '[ OK ]' } else { '[ KO ]' }
        if ($Detail) { '{0} {1,-40} {2}' -f $tag, $Label, $Detail } else { '{0} {1}' -f $tag, $Label }
    }

    function ConvertTo-DiagLine {
        param($Item)
        if ($null -eq $Item) { return }
        if ($Item -is [System.Management.Automation.ErrorRecord])       { return "[ERREUR] $($Item.Exception.Message)" }
        if ($Item -is [System.Management.Automation.WarningRecord])     { return "[ATTENTION] $($Item.Message)" }
        if ($Item -is [System.Management.Automation.VerboseRecord])     { return "[INFO] $($Item.Message)" }
        if ($Item -is [System.Management.Automation.InformationRecord]) { return "$($Item.MessageData)" }
        if ($Item -is [string]) { return $Item }
        ($Item | Out-String -Width 230).TrimEnd()
    }

    # Exécute un exécutable natif, sans stdin (évite les blocages sur une invite O/N),
    # nettoie la sortie et limite les lignes de progression (sfc, dism, chkdsk...).
    function Invoke-Native {
        param([string]$File, [string[]]$Arguments = @(), [switch]$Unicode, [string[]]$InputLines = @())
        $prevEnc = $null
        if ($Unicode) { try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.Encoding]::Unicode } catch { $prevEnc = $null } }
        $lastBucket = -1
        try {
            $InputLines | & $File @Arguments 2>&1 | ForEach-Object {
                $s = ("$_" -replace "`0", '').TrimEnd()
                if (-not $s.Trim()) { return }
                if ($s -match '(\d{1,3})(?:[.,]\d+)?\s?%') {
                    $bucket = [math]::Floor([int]$Matches[1] / 10)
                    if ($bucket -eq $lastBucket) { return }
                    $lastBucket = $bucket
                }
                $s
            }
            if ($LASTEXITCODE) { "[Code retour : $LASTEXITCODE]" }
        }
        catch { "[ERREUR] $File : $($_.Exception.Message)" }
        finally { if ($prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } } }
    }

    # ---------- Utilitaires ----------
    function Test-DiagAdmin {
        ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    function Test-Ping {
        param([string]$HostName, [int]$Count = 2, [int]$TimeoutMs = 1000)
        $p = New-Object System.Net.NetworkInformation.Ping
        try {
            for ($i = 0; $i -lt $Count; $i++) {
                try { if ($p.Send($HostName, $TimeoutMs).Status -eq 'Success') { return $true } } catch { }
            }
            return $false
        }
        finally { $p.Dispose() }
    }

    function Test-TcpPort {
        param([string]$HostName, [int]$Port, [int]$TimeoutMs = 2000)
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $c.BeginConnect($HostName, $Port, $null, $null)
            $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $c.Connected
            return [bool]$ok
        }
        catch { return $false }
        finally { $c.Close() }
    }

    function Get-DiagActiveConfig {
        @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.NetAdapter.Status -eq 'Up' -and $_.IPv4Address })
    }

    function Get-DiagDnsServers {
        @(Get-DiagActiveConfig | ForEach-Object { $_.DNSServer } | Where-Object { $_.AddressFamily -eq 2 } |
            ForEach-Object { $_.ServerAddresses } | Select-Object -Unique)
    }

    function Get-DiagPendingReboot {
        $r = New-Object System.Collections.Generic.List[string]
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $r.Add('Maintenance Windows (CBS)') }
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $r.Add('Windows Update') }
        $required = $r.Count -gt 0
        $p = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        if ($p -and $p.PendingFileRenameOperations) { $r.Add('Opérations sur fichiers en attente') }
        [pscustomobject]@{ Required = $required; Possible = ($r.Count -gt 0); Reasons = @($r) }
    }

    # ---------- Bilan de santé ----------
    function New-DiagCheck { param([string]$Status, [string]$Value, [string]$Detail = '') [pscustomobject]@{ Status = $Status; Value = $Value; Detail = $Detail } }

    function Get-DiagHealthLabels {
        [ordered]@{ Uptime = 'Démarré depuis'; Disk = 'Disque système'; Memory = 'Mémoire'; Network = 'Réseau'; Domain = 'Domaine'; Security = 'Sécurité'; Reboot = 'Redémarrage requis' }
    }

    function Get-DiagHealth {
        $h = [ordered]@{}

        # Uptime + mémoire
        try {
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            $up = (Get-Date) - $os.LastBootUpTime
            $st = 'ok'; if ($up.TotalDays -ge 30) { $st = 'bad' } elseif ($up.TotalDays -ge 7) { $st = 'warn' }
            $txt = if ($up.TotalDays -ge 1) { '{0} j {1} h' -f [math]::Floor($up.TotalDays), $up.Hours } else { '{0} h {1} min' -f $up.Hours, $up.Minutes }
            $h.Uptime = New-DiagCheck $st $txt ('Dernier démarrage : {0:dd/MM/yyyy HH:mm}. Au-delà de 7 jours, un redémarrage règle souvent lenteurs et mises à jour en attente.' -f $os.LastBootUpTime)

            $total = [double]$os.TotalVisibleMemorySize; $free = [double]$os.FreePhysicalMemory
            $pct = [math]::Round((1 - $free / $total) * 100)
            $st = 'ok'; if ($pct -ge 92) { $st = 'bad' } elseif ($pct -ge 80) { $st = 'warn' }
            $h.Memory = New-DiagCheck $st "$pct % utilisée" ('{0:N1} Go libres sur {1:N1} Go' -f ($free / 1MB), ($total / 1MB))
        }
        catch {
            $h.Uptime = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message
            $h.Memory = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message
        }

        # Disque système
        try {
            $d = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction Stop
            $pct = [math]::Round($d.FreeSpace / $d.Size * 100)
            $st = 'ok'; if ($pct -lt 7) { $st = 'bad' } elseif ($pct -lt 15) { $st = 'warn' }
            $h.Disk = New-DiagCheck $st "$pct % libre" ('{0} : {1:N1} Go libres sur {2:N0} Go' -f $env:SystemDrive, ($d.FreeSpace / 1GB), ($d.Size / 1GB))
        }
        catch { $h.Disk = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message }

        # Réseau
        try {
            $cfg = Get-DiagActiveConfig
            if (-not $cfg) { $h.Network = New-DiagCheck 'bad' 'Hors ligne' 'Aucune carte réseau connectée avec une adresse IPv4.' }
            else {
                $ips = @($cfg | ForEach-Object { $_.IPv4Address.IPAddress })
                $gw = @($cfg | ForEach-Object { $_.IPv4DefaultGateway.NextHop } | Where-Object { $_ }) | Select-Object -First 1
                $detail = "IP : $($ips -join ', ') - Passerelle : $gw"
                if (Test-TcpPort -HostName 'www.msftconnecttest.com' -Port 80 -TimeoutMs 2500) {
                    $h.Network = New-DiagCheck 'ok' 'Internet OK' $detail
                }
                elseif (@($ips | Where-Object { $_ -notlike '169.254.*' }).Count -eq 0) {
                    $h.Network = New-DiagCheck 'bad' 'APIPA' "Adresse 169.254.x.x : serveur DHCP injoignable. $detail"
                }
                elseif ($gw -and (Test-Ping -HostName $gw)) {
                    $h.Network = New-DiagCheck 'warn' 'Pas d’’Internet' "Réseau local OK mais pas d’accès Internet direct (proxy, pare-feu, box ?). $detail"
                }
                else { $h.Network = New-DiagCheck 'bad' 'Réseau KO' "Passerelle injoignable. $detail" }
            }
        }
        catch { $h.Network = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message }

        # Domaine
        try {
            $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
            if ($cs.PartOfDomain) {
                $ok = $null
                if (Get-Command Test-ComputerSecureChannel -ErrorAction SilentlyContinue) {
                    try { $ok = [bool](Test-ComputerSecureChannel -ErrorAction Stop) } catch { $ok = $null }
                }
                if ($null -eq $ok) {
                    $null = @() | & nltest.exe "/sc_query:$($cs.Domain)" 2>&1
                    if ($null -ne $LASTEXITCODE) { $ok = ($LASTEXITCODE -eq 0) }
                }
                if ($ok -eq $true) { $h.Domain = New-DiagCheck 'ok' 'Canal OK' "Domaine $($cs.Domain) - canal sécurisé fonctionnel" }
                elseif ($ok -eq $false) { $h.Domain = New-DiagCheck 'warn' 'Canal KO' "Domaine $($cs.Domain) - canal sécurisé KO ou contrôleur de domaine injoignable (hors site, VPN ?)" }
                else { $h.Domain = New-DiagCheck 'info' 'Non vérifié' "Domaine $($cs.Domain)" }
            }
            else {
                $aad = $false
                try { $aad = [bool](@(@() | & dsregcmd.exe /status 2>$null) -match 'AzureAdJoined\s*:\s*YES') } catch { }
                if ($aad) { $h.Domain = New-DiagCheck 'info' 'Entra ID' 'Poste joint à Microsoft Entra ID (Azure AD), pas à un domaine AD local.' }
                else { $h.Domain = New-DiagCheck 'info' 'Hors domaine' "Groupe de travail : $($cs.Workgroup)" }
            }
        }
        catch { $h.Domain = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message }

        # Sécurité
        try {
            $issues = @()
            $avNames = @()
            try {
                $avNames = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop |
                    Where-Object { $_.productState -band 0x1000 } | ForEach-Object { $_.displayName })
            } catch { }
            $def = $null; try { $def = Get-MpComputerStatus -ErrorAction Stop } catch { }
            $avOk = ($avNames.Count -gt 0) -or ($def -and $def.RealTimeProtectionEnabled)
            $fwOff = @(); try { $fwOff = @(Get-NetFirewallProfile -ErrorAction Stop | Where-Object { "$($_.Enabled)" -eq 'False' } | ForEach-Object { $_.Name }) } catch { }
            if ($fwOff.Count) { $issues += "pare-feu désactivé ($($fwOff -join ', '))" }
            if ($def -and $def.RealTimeProtectionEnabled -and $def.AntivirusSignatureAge -gt 7) { $issues += "signatures Defender anciennes ($($def.AntivirusSignatureAge) j)" }
            $avTxt = if ($avNames.Count) { $avNames -join ', ' } elseif ($def -and $def.RealTimeProtectionEnabled) { 'Microsoft Defender' } else { 'aucun' }
            if (-not $avOk) { $h.Security = New-DiagCheck 'bad' 'Antivirus off' 'Aucun antivirus actif détecté.' }
            elseif ($issues.Count) { $h.Security = New-DiagCheck 'warn' 'À vérifier' ("Antivirus : $avTxt - " + ($issues -join ' ; ')) }
            else { $h.Security = New-DiagCheck 'ok' 'Protégé' "Antivirus : $avTxt - pare-feu actif sur tous les profils" }
        }
        catch { $h.Security = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message }

        # Redémarrage en attente
        try {
            $pr = Get-DiagPendingReboot
            if ($pr.Required) { $h.Reboot = New-DiagCheck 'warn' 'Oui' ('Redémarrage requis : ' + ($pr.Reasons -join ', ')) }
            elseif ($pr.Possible) { $h.Reboot = New-DiagCheck 'info' 'Possible' ('Indice : ' + ($pr.Reasons -join ', ')) }
            else { $h.Reboot = New-DiagCheck 'ok' 'Non' 'Aucun redémarrage en attente détecté.' }
        }
        catch { $h.Reboot = New-DiagCheck 'info' 'Indisponible' $_.Exception.Message }

        [pscustomobject]$h
    }

    # ---------- Sections réutilisées par les actions et le rapport ----------
    function Get-DiagSystemInfo {
        $os   = Get-CimInstance -ClassName Win32_OperatingSystem
        $cs   = Get-CimInstance -ClassName Win32_ComputerSystem
        $bios = Get-CimInstance -ClassName Win32_BIOS
        $cpu  = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
        $cv   = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $dom  = if ($cs.PartOfDomain) { "$($cs.Domain) (domaine)" } else { "$($cs.Workgroup) (groupe de travail)" }
        $biosDate = if ($bios.ReleaseDate) { '{0:dd/MM/yyyy}' -f $bios.ReleaseDate } else { '?' }
        [pscustomobject][ordered]@{
            'Nom du poste'        = $env:COMPUTERNAME
            'Utilisateur'         = "$env:USERDOMAIN\$env:USERNAME"
            'Système'             = $os.Caption
            'Version'             = "$($cv.DisplayVersion) (build $($os.BuildNumber).$($cv.UBR))"
            'Architecture'        = $os.OSArchitecture
            'Fabricant / modèle'  = "$($cs.Manufacturer) $($cs.Model)"
            'N° de série'         = $bios.SerialNumber
            'BIOS'                = "$($bios.SMBIOSBIOSVersion) du $biosDate"
            'Processeur'          = "$($cpu.Name)".Trim()
            'Mémoire'             = '{0:N1} Go' -f ($cs.TotalPhysicalMemory / 1GB)
            'Domaine / groupe'    = $dom
            'Windows installé le' = '{0:dd/MM/yyyy}' -f $os.InstallDate
            'Dernier démarrage'   = '{0:dd/MM/yyyy HH:mm}' -f $os.LastBootUpTime
            'Serveur d’’ouverture' = $env:LOGONSERVER
        }
    }

    function Get-DiagDisks {
        Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' | Select-Object `
            @{ n = 'Lecteur'; e = { $_.DeviceID } },
            @{ n = 'Nom'; e = { $_.VolumeName } },
            @{ n = 'FS'; e = { $_.FileSystem } },
            @{ n = 'Taille (Go)'; e = { [math]::Round($_.Size / 1GB, 1) } },
            @{ n = 'Libre (Go)'; e = { [math]::Round($_.FreeSpace / 1GB, 1) } },
            @{ n = '% libre'; e = { if ($_.Size) { [math]::Round($_.FreeSpace / $_.Size * 100) } else { 0 } } },
            @{ n = 'État'; e = { $p = if ($_.Size) { $_.FreeSpace / $_.Size * 100 } else { 0 }; if ($p -lt 7) { 'CRITIQUE' } elseif ($p -lt 15) { 'Faible' } else { 'OK' } } } | Out-Table
        Write-Section 'Disques physiques'
        try {
            Get-PhysicalDisk -ErrorAction Stop | Select-Object FriendlyName, MediaType, BusType,
                @{ n = 'Taille (Go)'; e = { [math]::Round($_.Size / 1GB) } }, HealthStatus, OperationalStatus | Out-Table
        }
        catch { "  Informations indisponibles : $($_.Exception.Message)" }
    }

    function Get-DiagIPConfig {
        $cfgs = @(Get-NetIPConfiguration -Detailed -ErrorAction SilentlyContinue | Where-Object { $_.NetAdapter.Status -eq 'Up' })
        if (-not $cfgs) { return '  Aucune carte réseau connectée.' }
        foreach ($c in $cfgs) {
            $dhcp = (Get-NetIPInterface -InterfaceIndex $c.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).Dhcp
            [pscustomobject][ordered]@{
                'Interface'   = $c.InterfaceAlias
                'Carte'       = $c.InterfaceDescription
                'Adresse MAC' = $c.NetAdapter.MacAddress
                'Vitesse'     = $c.NetAdapter.LinkSpeed
                'DHCP'        = $dhcp
                'IPv4'        = ($c.IPv4Address | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ', '
                'Passerelle'  = ($c.IPv4DefaultGateway | ForEach-Object { $_.NextHop }) -join ', '
                'DNS'         = ($c.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses }) -join ', '
                'Suffixe DNS' = (Get-DnsClient -InterfaceIndex $c.InterfaceIndex -ErrorAction SilentlyContinue).ConnectionSpecificSuffix
                'Profil'      = $c.NetProfile.NetworkCategory
            } | Out-List
            ''
        }
    }

    function Invoke-DiagConnectivity {
        $cfg = Get-DiagActiveConfig
        Write-Check ($cfg.Count -gt 0) 'Carte réseau connectée' (($cfg | ForEach-Object { $_.InterfaceAlias }) -join ', ')
        if (-not $cfg) { ''; 'Diagnostic : aucune carte connectée (câble, Wi-Fi, carte désactivée, mode avion ?).'; return }

        $ips   = @($cfg | ForEach-Object { $_.IPv4Address.IPAddress })
        $valid = @($ips | Where-Object { $_ -notlike '169.254.*' })
        Write-Check ($valid.Count -gt 0) 'Adresse IPv4 valide (hors APIPA)' ($ips -join ', ')

        $gw = @($cfg | ForEach-Object { $_.IPv4DefaultGateway.NextHop } | Where-Object { $_ }) | Select-Object -First 1
        $gwOk = $false
        if ($gw) { $gwOk = Test-Ping -HostName $gw }
        $gwTxt = if ($gw) { $gw } else { 'aucune passerelle' }
        Write-Check $gwOk 'Passerelle joignable (ping)' $gwTxt

        foreach ($d in (Get-DiagDnsServers)) { Write-Check (Test-Ping -HostName $d) 'Serveur DNS joignable (ping)' $d }

        $dnsOk = $false; $dnsTxt = ''
        try {
            $r = Resolve-DnsName -Name 'www.microsoft.com' -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress } | Select-Object -First 1
            $dnsOk = [bool]$r; $dnsTxt = "$($r.IPAddress)"
        } catch { $dnsTxt = $_.Exception.Message }
        Write-Check $dnsOk 'Résolution DNS (www.microsoft.com)' $dnsTxt

        $pingNet = Test-Ping -HostName '8.8.8.8'
        Write-Check $pingNet 'Ping Internet par IP (8.8.8.8)'
        $https = Test-TcpPort -HostName 'www.microsoft.com' -Port 443
        Write-Check $https 'Connexion HTTPS sortante (443)'

        ''
        if ($valid.Count -eq 0)          { 'Diagnostic : adresse APIPA (169.254.x.x) - le DHCP ne répond pas. Vérifier câble / VLAN / serveur DHCP puis « Renouveler l’’adresse IP ».' }
        elseif (-not $gw)                { 'Diagnostic : aucune passerelle configurée - configuration IP incomplète (IP fixe mal saisie ?).' }
        elseif ($https)                  { 'Diagnostic : connectivité réseau et Internet fonctionnelles.' }
        elseif (-not $dnsOk -and $pingNet) { 'Diagnostic : Internet joignable par IP mais la résolution DNS échoue - vérifier les serveurs DNS, puis « Vider le cache DNS ».' }
        elseif (-not $gwOk -and -not $pingNet) { 'Diagnostic : passerelle injoignable - problème local (câble, switch, Wi-Fi, VLAN, pare-feu).' }
        elseif ($dnsOk)                  { 'Diagnostic : DNS OK mais HTTPS bloqué - proxy, pare-feu ou filtrage web probable.' }
        else                             { 'Diagnostic : accès Internet partiel - vérifier proxy et pare-feu.' }
    }

    function Get-DiagStoppedServices {
        $ignore = 'gupdate', 'gupdatem', 'edgeupdate', 'edgeupdatem', 'sppsvc', 'MapsBroker', 'RemoteRegistry', 'WbioSrvc', 'BITS',
                  'CDPSvc', 'tiledatamodelsvc', 'DoSvc', 'UsoSvc', 'ShellHWDetection', 'TrustedInstaller', 'wuauserv', 'StateRepository',
                  'GoogleUpdater*', 'OneSyncSvc*', 'CDPUserSvc*', 'WpnUserService*', 'clr_optimization*', 'MozillaMaintenance', 'AdobeARMservice'
        Get-CimInstance -ClassName Win32_Service -Filter "StartMode='Auto' AND State<>'Running'" |
            Where-Object { $n = $_.Name; -not ($ignore | Where-Object { $n -like $_ }) } |
            Select-Object @{ n = 'Service'; e = { $_.DisplayName } }, @{ n = 'Nom'; e = { $_.Name } },
                @{ n = 'État'; e = { $_.State } }, @{ n = 'Code sortie'; e = { $_.ExitCode } }
    }

    function Get-DiagRecentErrors {
        param([int]$Hours = 24)
        $ev = @()
        foreach ($log in 'System', 'Application') {
            try { $ev += @(Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2; StartTime = (Get-Date).AddHours(-$Hours) } -MaxEvents 300 -ErrorAction Stop) } catch { }
        }
        if (-not $ev) { return }
        $ev | Group-Object LogName, ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 25 `
            @{ n = 'Nb'; e = { $_.Count } },
            @{ n = 'Journal'; e = { $_.Group[0].LogName } },
            @{ n = 'Source'; e = { $_.Group[0].ProviderName } },
            @{ n = 'ID'; e = { $_.Group[0].Id } },
            @{ n = 'Dernière'; e = { $_.Group[0].TimeCreated.ToString('dd/MM HH:mm') } },
            @{ n = 'Message'; e = { $m = @("$($_.Group[0].Message)" -split "`r?`n")[0]; if ($m.Length -gt 110) { $m.Substring(0, 110) + '…' } else { $m } } }
    }

    function Get-DiagCrashes {
        param([int]$Days = 30)
        $ev = @()
        try {
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41, 6008, 1001; StartTime = (Get-Date).AddDays(-$Days) } -ErrorAction Stop |
                Where-Object { $_.Id -ne 1001 -or $_.ProviderName -match 'WER-SystemErrorReporting|BugCheck' })
        } catch { }
        if ($ev.Count) {
            $ev | Select-Object -First 30 @{ n = 'Date'; e = { $_.TimeCreated.ToString('dd/MM/yyyy HH:mm') } },
                @{ n = 'ID'; e = { $_.Id } },
                @{ n = 'Type'; e = { switch ($_.Id) { 41 { 'Arrêt brutal (Kernel-Power)' } 6008 { 'Arrêt inattendu' } 1001 { 'Écran bleu (BugCheck)' } default { '' } } } },
                @{ n = 'Détail'; e = { $m = @("$($_.Message)" -split "`r?`n")[0]; if ($m.Length -gt 100) { $m.Substring(0, 100) + '…' } else { $m } } } | Out-Table
        }
        else { "  Aucun arrêt inattendu ni écran bleu sur les $Days derniers jours." }
        Write-Section 'Fichiers de vidage (Minidump)'
        $dumps = @(Get-ChildItem -Path (Join-Path $env:SystemRoot 'Minidump') -Filter *.dmp -ErrorAction SilentlyContinue)
        if ($dumps.Count) { $dumps | Sort-Object LastWriteTime -Descending | Select-Object -First 10 Name, @{ n = 'Date'; e = { $_.LastWriteTime.ToString('dd/MM/yyyy HH:mm') } }, @{ n = 'Ko'; e = { [math]::Round($_.Length / 1KB) } } | Out-Table }
        else { '  Aucun minidump trouvé (ou accès refusé sans droits administrateur).' }
    }

    function Get-DiagUpdates {
        Write-Section 'Redémarrage en attente'
        $pr = Get-DiagPendingReboot
        if ($pr.Possible) { '  Oui / possible : ' + ($pr.Reasons -join ', ') } else { '  Non' }
        Write-Section 'Service Windows Update'
        $s = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
        "  État : $($s.Status) - démarrage : $($s.StartType)"
        Write-Section 'Historique Windows Update (20 derniers)'
        try {
            $session  = New-Object -ComObject Microsoft.Update.Session
            $searcher = $session.CreateUpdateSearcher()
            $count    = $searcher.GetTotalHistoryCount()
            if ($count -gt 0) {
                $searcher.QueryHistory(0, [math]::Min(20, $count)) | Where-Object { $_.Title } | Select-Object `
                    @{ n = 'Date'; e = { $_.Date.ToLocalTime().ToString('dd/MM/yyyy HH:mm') } },
                    @{ n = 'Résultat'; e = { switch ($_.ResultCode) { 1 { 'En cours' } 2 { 'Réussi' } 3 { 'Réussi (erreurs)' } 4 { 'ÉCHEC' } 5 { 'Annulé' } default { "$_" } } } },
                    @{ n = 'Mise à jour'; e = { $_.Title } } | Out-Table
            }
            else { '  Historique vide.' }
        }
        catch { "  Historique indisponible : $($_.Exception.Message)" }
        Write-Section 'Correctifs installés (10 derniers)'
        Get-HotFix -ErrorAction SilentlyContinue | Sort-Object { try { [datetime]$_.InstalledOn } catch { [datetime]::MinValue } } -Descending |
            Select-Object -First 10 HotFixID, Description, @{ n = 'Installé le'; e = { try { ([datetime]$_.InstalledOn).ToString('dd/MM/yyyy') } catch { '' } } } | Out-Table
    }

    function Get-DiagPrinters {
        $sp = Get-Service -Name Spooler -ErrorAction SilentlyContinue
        "Service spouleur      : $($sp.Status)"
        $def = Get-CimInstance -ClassName Win32_Printer -Filter 'Default=TRUE' -ErrorAction SilentlyContinue | Select-Object -First 1
        "Imprimante par défaut : $($def.Name)"
        ''
        Get-Printer -ErrorAction SilentlyContinue | Select-Object Name, DriverName, PortName,
            @{ n = 'État'; e = { $_.PrinterStatus } },
            @{ n = 'Partagée'; e = { $_.Shared } },
            @{ n = 'Travaux'; e = { @(Get-PrintJob -PrinterObject $_ -ErrorAction SilentlyContinue).Count } } | Out-Table
    }

    function Get-DiagSecurity {
        Write-Section 'Antivirus déclarés (Centre de sécurité)'
        try {
            Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop | Select-Object `
                @{ n = 'Produit'; e = { $_.displayName } },
                @{ n = 'Activé'; e = { if ($_.productState -band 0x1000) { 'Oui' } else { 'Non' } } },
                @{ n = 'Signatures'; e = { if ($_.productState -band 0x10) { 'Obsolètes' } else { 'À jour' } } } | Out-Table
        }
        catch { '  Non disponible (Windows Server ou WMI indisponible).' }
        Write-Section 'Microsoft Defender'
        try {
            $m = Get-MpComputerStatus -ErrorAction Stop
            [pscustomobject][ordered]@{
                'Service actif'           = $m.AMServiceEnabled
                'Antivirus actif'         = $m.AntivirusEnabled
                'Protection temps réel'   = $m.RealTimeProtectionEnabled
                'Mode'                    = $m.AMRunningMode
                'Signatures du'           = $m.AntivirusSignatureLastUpdated
                'Âge des signatures (j)'  = $m.AntivirusSignatureAge
                'Dernière analyse rapide' = $m.QuickScanEndTime
            } | Out-List
        }
        catch { '  Defender non disponible ou remplacé par un autre antivirus.' }
        Write-Section 'Pare-feu Windows'
        try {
            Get-NetFirewallProfile -ErrorAction Stop | Select-Object @{ n = 'Profil'; e = { $_.Name } }, @{ n = 'Activé'; e = { $_.Enabled } },
                @{ n = 'Entrant par défaut'; e = { $_.DefaultInboundAction } }, @{ n = 'Sortant par défaut'; e = { $_.DefaultOutboundAction } } | Out-Table
        }
        catch { "  Indisponible : $($_.Exception.Message)" }
        Write-Section 'Profil des réseaux connectés'
        Get-NetConnectionProfile -ErrorAction SilentlyContinue | Select-Object Name, InterfaceAlias, NetworkCategory | Out-Table
    }

    function Get-DiagStartup {
        Get-CimInstance -ClassName Win32_StartupCommand -ErrorAction SilentlyContinue |
            Select-Object @{ n = 'Nom'; e = { $_.Name } }, @{ n = 'Commande'; e = { $_.Command } }, @{ n = 'Emplacement'; e = { $_.Location } }, @{ n = 'Utilisateur'; e = { $_.User } }
    }

    function Get-DiagDeviceErrors {
        Get-CimInstance -ClassName Win32_PnPEntity -Filter 'ConfigManagerErrorCode<>0' -ErrorAction SilentlyContinue | Select-Object `
            @{ n = 'Périphérique'; e = { $_.Name } },
            @{ n = 'Code'; e = { $_.ConfigManagerErrorCode } },
            @{ n = 'Signification'; e = { switch ($_.ConfigManagerErrorCode) { 1 { 'Mal configuré' } 10 { 'Ne peut pas démarrer' } 22 { 'Désactivé' } 28 { 'Pilote non installé' } 31 { 'Ne fonctionne pas correctement' } 43 { 'Arrêté (problème signalé)' } 45 { 'Non connecté' } default { "Code $_" } } } },
            @{ n = 'ID matériel'; e = { $_.PNPDeviceID } }
    }
}

# Chargement des fonctions dans la session de l'interface
. $Helpers

# Script « enveloppe » exécuté dans chaque runspace d'arrière-plan
$Wrapper = {
    param($__Helpers, $__Code, $__Params, $__Raw)
    . ([scriptblock]::Create($__Helpers))
    $__sb = [scriptblock]::Create($__Code)
    if ($__Raw) { & $__sb @__Params }
    else { & $__sb @__Params *>&1 | ForEach-Object { ConvertTo-DiagLine $_ } }
}

# =================================================================================================
#  CATALOGUE DES ACTIONS
# =================================================================================================
$script:Actions = New-Object System.Collections.Generic.List[object]
function Add-DiagAction {
    param(
        [string]$Category, [string]$Name, [string]$Description,
        [scriptblock]$Script, [scriptblock]$Launch,
        [switch]$Admin, [string]$Confirm,
        [ValidateSet('none', 'host', 'hostport')][string]$Target = 'none'
    )
    $script:Actions.Add([pscustomobject]@{
        Category = $Category; Name = $Name; Description = $Description; Script = $Script; Launch = $Launch
        Admin = [bool]$Admin; Confirm = $Confirm; Target = $Target
    })
}

# ---------------------------------------------- Système
Add-DiagAction 'Système' 'Bilan de santé (texte)' 'Affiche le bilan de santé détaillé dans la console.' {
    $h = Get-DiagHealth; $l = Get-DiagHealthLabels
    foreach ($k in $l.Keys) {
        $c = $h.$k
        '{0,-7} {1,-20} {2,-16} {3}' -f ('[' + $c.Status.ToUpper() + ']'), $l[$k], $c.Value, $c.Detail
    }
}
Add-DiagAction 'Système' 'Informations système' 'OS, build, modèle, n° de série, BIOS, CPU, RAM, domaine, dernier démarrage.' {
    Get-DiagSystemInfo | Out-List
}
Add-DiagAction 'Système' 'Ressources (CPU / RAM / processus)' 'Charge CPU, mémoire utilisée et processus les plus gourmands.' {
    $load = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $tot = $os.TotalVisibleMemorySize / 1MB; $free = $os.FreePhysicalMemory / 1MB
    'Charge CPU : {0} %' -f [math]::Round($load)
    'Mémoire    : {0:N1} / {1:N1} Go utilisés ({2} %)' -f ($tot - $free), $tot, [math]::Round(($tot - $free) / $tot * 100)
    Write-Section 'Top 10 processus - mémoire'
    Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 10 Name, Id,
        @{ n = 'RAM (Mo)'; e = { [math]::Round($_.WorkingSet64 / 1MB) } }, @{ n = 'CPU (s)'; e = { [math]::Round($_.CPU, 1) } } | Out-Table
    Write-Section 'Top 10 processus - temps CPU cumulé'
    Get-Process | Sort-Object CPU -Descending | Select-Object -First 10 Name, Id,
        @{ n = 'CPU (s)'; e = { [math]::Round($_.CPU, 1) } }, @{ n = 'RAM (Mo)'; e = { [math]::Round($_.WorkingSet64 / 1MB) } } | Out-Table
}
Add-DiagAction 'Système' 'Disques et espace libre' 'Volumes, espace libre et santé des disques physiques.' { Get-DiagDisks }
Add-DiagAction 'Système' 'Périphériques en erreur' 'Matériel signalé en erreur dans le Gestionnaire de périphériques (pilotes manquants...).' {
    Get-DiagDeviceErrors | Out-Table
}
Add-DiagAction 'Système' 'Logiciels installés' 'Liste des programmes installés (machine et utilisateur).' {
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $apps = @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and -not $_.SystemComponent } |
        Sort-Object DisplayName -Unique)
    "$($apps.Count) logiciel(s) installé(s)"
    ''
    $apps | Select-Object @{ n = 'Nom'; e = { $_.DisplayName } }, @{ n = 'Version'; e = { $_.DisplayVersion } },
        @{ n = 'Éditeur'; e = { $_.Publisher } }, @{ n = 'Installé le'; e = { $_.InstallDate } } | Out-Table
}
Add-DiagAction 'Système' 'Programmes au démarrage' 'Programmes lancés automatiquement à l’’ouverture de session.' { Get-DiagStartup | Out-Table }
Add-DiagAction 'Système' 'Batterie' 'État de la batterie et génération du rapport powercfg.' {
    $b = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue)
    if (-not $b.Count) { 'Aucune batterie détectée (poste fixe).'; return }
    $b | Select-Object Name, @{ n = 'Charge (%)'; e = { $_.EstimatedChargeRemaining } },
        @{ n = 'État'; e = { switch ($_.BatteryStatus) { 1 { 'Sur batterie' } 2 { 'Secteur' } 3 { 'Chargée' } 6 { 'En charge' } default { "Code $_" } } } } | Out-Table
    $f = Join-Path $env:TEMP 'battery-report.html'
    Invoke-Native powercfg.exe @('/batteryreport', '/output', $f)
    if (Test-Path $f) { "Rapport détaillé (capacité d’origine vs actuelle) : $f"; Start-Process $f }
}

# ---------------------------------------------- Réseau
Add-DiagAction 'Réseau' 'Test de connectivité complet' 'Teste carte, IP, passerelle, DNS, Internet et HTTPS, puis propose un diagnostic.' { Invoke-DiagConnectivity }
Add-DiagAction 'Réseau' 'Configuration IP' 'Cartes actives : IP, masque, passerelle, DNS, DHCP, MAC, vitesse.' { Get-DiagIPConfig }
Add-DiagAction 'Réseau' 'ipconfig /all' 'Sortie brute de ipconfig /all.' { Invoke-Native ipconfig.exe @('/all') }
Add-DiagAction 'Réseau' 'Ping de la cible' 'Ping (4 paquets) vers la cible saisie en haut.' -Target host {
    param($Target) Invoke-Native ping.exe @('-n', '4', $Target)
}
Add-DiagAction 'Réseau' 'Traceroute vers la cible' 'Chemin réseau jusqu’’à la cible (20 sauts max).' -Target host {
    param($Target) Invoke-Native tracert.exe @('-d', '-h', '20', '-w', '800', $Target)
}
Add-DiagAction 'Réseau' 'Résolution DNS de la cible' 'Résout la cible et compare la réponse de chaque serveur DNS configuré.' -Target host {
    param($Target)
    try {
        Resolve-DnsName -Name $Target -ErrorAction Stop | Select-Object Name, Type, TTL,
            @{ n = 'Valeur'; e = { if ($_.IPAddress) { $_.IPAddress } elseif ($_.NameHost) { $_.NameHost } else { $_.Strings -join ' ' } } } | Out-Table
    }
    catch { "[ERREUR] Résolution impossible : $($_.Exception.Message)" }
    Write-Section 'Réponse de chaque serveur DNS'
    foreach ($srv in (Get-DiagDnsServers)) {
        try {
            $r = @(Resolve-DnsName -Name $Target -Server $srv -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress -or $_.NameHost })
            '{0,-16} -> {1}' -f $srv, (($r | ForEach-Object { if ($_.IPAddress) { $_.IPAddress } else { $_.NameHost } }) -join ', ')
        }
        catch { '{0,-16} -> ÉCHEC ({1})' -f $srv, $_.Exception.Message }
    }
}
Add-DiagAction 'Réseau' 'Test de port TCP' 'Teste le port saisi, ou les ports courants si le champ Port est vide.' -Target hostport {
    param($Target, $Port)
    $names = @{ 53 = 'DNS'; 80 = 'HTTP'; 135 = 'RPC'; 139 = 'NetBIOS'; 443 = 'HTTPS'; 445 = 'SMB (partages)'; 3389 = 'Bureau à distance'; 5985 = 'WinRM'; 9100 = 'Impression RAW' }
    $ports = if ($Port) { @([int]$Port) } else { @(53, 80, 135, 139, 443, 445, 3389, 5985, 9100) }
    "Test TCP vers $Target"
    ''
    foreach ($p in $ports) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ok = Test-TcpPort -HostName $Target -Port $p -TimeoutMs 2000
        $sw.Stop()
        $label = if ($names.ContainsKey($p)) { $names[$p] } else { '' }
        if ($ok) { '[ OUVERT ] {0,-6} {1,-20} ({2} ms)' -f $p, $label, $sw.ElapsedMilliseconds }
        else     { '[ FERMÉ  ] {0,-6} {1,-20} (pas de réponse)' -f $p, $label }
    }
}
Add-DiagAction 'Réseau' 'Wi-Fi' 'Réseau Wi-Fi connecté, signal, débit, canal.' { Invoke-Native netsh.exe @('wlan', 'show', 'interfaces') }
Add-DiagAction 'Réseau' 'Proxy configuré' 'Proxy système (WinHTTP) et proxy de l’’utilisateur.' {
    Write-Section 'Proxy WinHTTP (système)'
    Invoke-Native netsh.exe @('winhttp', 'show', 'proxy')
    Write-Section 'Proxy utilisateur'
    $is = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    [pscustomobject][ordered]@{
        'Proxy activé'  = [bool]$is.ProxyEnable
        'Serveur proxy' = $is.ProxyServer
        'Exceptions'    = $is.ProxyOverride
        'Script PAC'    = $is.AutoConfigURL
    } | Out-List
}
Add-DiagAction 'Réseau' 'Connexions TCP établies' 'Connexions actives avec le processus associé.' {
    $procs = @{}; Get-Process | ForEach-Object { $procs[$_.Id] = $_.ProcessName }
    Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $_.RemoteAddress -notin '127.0.0.1', '::1' } |
        Sort-Object OwningProcess | Select-Object @{ n = 'Processus'; e = { $procs[[int]$_.OwningProcess] } }, @{ n = 'PID'; e = { $_.OwningProcess } },
            @{ n = 'Local'; e = { "$($_.LocalAddress):$($_.LocalPort)" } }, @{ n = 'Distant'; e = { "$($_.RemoteAddress):$($_.RemotePort)" } } | Out-Table
}
Add-DiagAction 'Réseau' 'Lecteurs réseau mappés' 'Lecteurs réseau et partages connectés de la session.' {
    Invoke-Native net.exe @('use')
    if (Test-DiagAdmin) { ''; 'Remarque : en mode administrateur, les lecteurs mappés de la session standard peuvent ne pas apparaître (séparation UAC).' }
}

# ---------------------------------------------- Domaine & compte
Add-DiagAction 'Domaine et compte' 'Session et compte utilisateur' 'Compte, SID, serveur d’’ouverture, droits admin, infos du compte AD.' {
    Invoke-Native whoami.exe @('/user', '/fo', 'list')
    ''
    "Serveur d’ouverture : $env:LOGONSERVER"
    "Profil              : $env:USERPROFILE"
    "Droits admin        : $(if (Test-DiagAdmin) { 'Oui (élevé)' } else { 'Non' })"
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.PartOfDomain -and $env:USERDOMAIN -ne $env:COMPUTERNAME) {
        Write-Section 'Compte de domaine (net user /domain)'
        Invoke-Native net.exe @('user', $env:USERNAME, '/domain')
    }
}
Add-DiagAction 'Domaine et compte' 'Canal sécurisé avec le domaine' 'Vérifie la relation d’’approbation poste / domaine et le contrôleur utilisé.' {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if (-not $cs.PartOfDomain) { "Poste hors domaine AD (groupe de travail : $($cs.Workgroup))."; 'Pour un poste Microsoft Entra, utilisez « Jonction Entra ID ».'; return }
    "Domaine : $($cs.Domain)"
    if (Get-Command Test-ComputerSecureChannel -ErrorAction SilentlyContinue) {
        try {
            if (Test-ComputerSecureChannel -ErrorAction Stop) { '[ OK ] Canal sécurisé fonctionnel.' }
            else { '[ KO ] Canal sécurisé rompu -> action « Réparer le canal sécurisé » (admin).' }
        }
        catch { "[ERREUR] $($_.Exception.Message)" }
    }
    Write-Section 'nltest /sc_query'
    Invoke-Native nltest.exe @("/sc_query:$($cs.Domain)")
    Write-Section 'Contrôleur de domaine (nltest /dsgetdc)'
    Invoke-Native nltest.exe @("/dsgetdc:$($cs.Domain)")
}
Add-DiagAction 'Domaine et compte' 'Jonction Entra ID (dsregcmd)' 'État de jonction Microsoft Entra / hybride, tenant, PRT.' {
    $keys = 'AzureAdJoined', 'EnterpriseJoined', 'DomainJoined', 'WorkplaceJoined', 'DomainName', 'TenantName', 'TenantId', 'DeviceId', 'AzureAdPrt', 'AzureAdPrtUpdateTime', 'NgcSet', 'MdmUrl'
    $pattern = '^\s*(' + ($keys -join '|') + ')\s*:'
    Invoke-Native dsregcmd.exe @('/status') | Where-Object { $_ -match $pattern -or $_ -like '`[Code*' }
}
Add-DiagAction 'Domaine et compte' 'Stratégies appliquées (gpresult)' 'Résumé des GPO appliquées (partie ordinateur visible en admin).' { Invoke-Native gpresult.exe @('/r') }
Add-DiagAction 'Domaine et compte' 'Rapport GPO détaillé (HTML)' 'Génère et ouvre le rapport gpresult au format HTML.' {
    $f = Join-Path $env:TEMP ('gpresult_{0:yyyyMMdd_HHmmss}.html' -f (Get-Date))
    Invoke-Native gpresult.exe @('/h', $f, '/f')
    if (Test-Path $f) { "Rapport généré : $f"; Start-Process $f }
}
Add-DiagAction 'Domaine et compte' 'Forcer la mise à jour des GPO' 'gpupdate /force (sans redémarrage ni fermeture de session automatique).' -Confirm 'Lancer gpupdate /force sur ce poste ?' {
    Invoke-Native gpupdate.exe @('/force') -InputLines @('N', 'N')
}
Add-DiagAction 'Domaine et compte' 'Synchronisation de l’’heure' 'Source NTP, état et écart avec le contrôleur de domaine (Kerberos tolère 5 min).' {
    Invoke-Native w32tm.exe @('/query', '/status')
    $ref = 'time.windows.com'
    if ($env:LOGONSERVER -and $env:LOGONSERVER -ne "\\$env:COMPUTERNAME") { $ref = $env:LOGONSERVER.TrimStart('\') }
    Write-Section "Écart avec $ref"
    Invoke-Native w32tm.exe @('/stripchart', "/computer:$ref", '/samples:3', '/dataonly')
}
Add-DiagAction 'Domaine et compte' 'Administrateurs locaux' 'Membres du groupe Administrateurs local.' {
    try {
        Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Select-Object Name, ObjectClass, PrincipalSource | Out-Table
    }
    catch {
        $g = (New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
        Invoke-Native net.exe @('localgroup', $g)
    }
}

# ---------------------------------------------- Services & journaux
Add-DiagAction 'Services et journaux' 'Services automatiques arrêtés' 'Services en démarrage automatique qui ne tournent pas (hors services connus pour s’’arrêter seuls).' {
    Get-DiagStoppedServices | Out-Table
}
Add-DiagAction 'Services et journaux' 'Erreurs critiques (24 h)' 'Erreurs et événements critiques Système / Application, regroupés par source.' {
    Get-DiagRecentErrors -Hours 24 | Out-Table
}
Add-DiagAction 'Services et journaux' 'Erreurs critiques (7 jours)' 'Même analyse sur 7 jours.' {
    Get-DiagRecentErrors -Hours 168 | Out-Table
}
Add-DiagAction 'Services et journaux' 'Arrêts inattendus / écrans bleus' 'Kernel-Power 41, arrêts inattendus 6008, BugCheck 1001 et minidumps (30 jours).' { Get-DiagCrashes -Days 30 }
Add-DiagAction 'Services et journaux' 'Windows Update' 'Historique des mises à jour, échecs, correctifs et redémarrage en attente.' { Get-DiagUpdates }
Add-DiagAction 'Services et journaux' 'Imprimantes et files d’’attente' 'Spouleur, imprimante par défaut, pilotes, ports, travaux en attente.' { Get-DiagPrinters }
Add-DiagAction 'Services et journaux' 'Antivirus et pare-feu' 'Antivirus déclarés, état Defender, profils de pare-feu.' { Get-DiagSecurity }

# ---------------------------------------------- Réparations
Add-DiagAction 'Réparations' 'Vider le cache DNS' 'ipconfig /flushdns - utile après un changement d’’enregistrement DNS.' { Invoke-Native ipconfig.exe @('/flushdns') }
Add-DiagAction 'Réparations' 'Renouveler l’’adresse IP (DHCP)' 'ipconfig /release puis /renew. Coupure réseau de quelques secondes.' -Admin `
    -Confirm 'Le poste va perdre le réseau quelques secondes (attention si vous êtes en prise en main à distance). Continuer ?' {
    Invoke-Native ipconfig.exe @('/release')
    Start-Sleep -Seconds 2
    Invoke-Native ipconfig.exe @('/renew')
    Write-Section 'Nouvelle configuration'
    Get-DiagActiveConfig | ForEach-Object { '{0,-25} {1}' -f $_.InterfaceAlias, (($_.IPv4Address | ForEach-Object { $_.IPAddress }) -join ', ') }
}
Add-DiagAction 'Réparations' 'Réinitialiser Winsock et TCP/IP' 'netsh winsock reset + netsh int ip reset. Redémarrage nécessaire.' -Admin `
    -Confirm 'Réinitialiser la pile réseau (Winsock / TCP-IP) ? Un redémarrage sera nécessaire.' {
    Invoke-Native netsh.exe @('winsock', 'reset')
    Invoke-Native netsh.exe @('int', 'ip', 'reset')
    ''
    '>>> Redémarrez le poste pour finaliser la réinitialisation.'
}
Add-DiagAction 'Réparations' 'Redémarrer le spouleur et purger la file' 'Arrête le spouleur, supprime les travaux bloqués, redémarre le service.' -Admin `
    -Confirm 'Tous les travaux d’’impression en attente seront supprimés. Continuer ?' {
    'Arrêt du spouleur...'
    Stop-Service -Name Spooler -Force -ErrorAction Stop
    $dir = Join-Path $env:SystemRoot 'System32\spool\PRINTERS'
    $files = @(Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue)
    $files | Remove-Item -Force -ErrorAction SilentlyContinue
    "$($files.Count) fichier(s) supprimé(s) de la file d’attente."
    'Redémarrage du spouleur...'
    Start-Service -Name Spooler
    "État : $((Get-Service -Name Spooler).Status)"
}
Add-DiagAction 'Réparations' 'Nettoyer les fichiers temporaires' 'Vide le dossier TEMP de l’’utilisateur (et C:\Windows\Temp en admin).' `
    -Confirm 'Supprimer les fichiers temporaires ? Les fichiers en cours d’’utilisation seront ignorés.' {
    $targets = @($env:TEMP)
    if (Test-DiagAdmin) { $targets += (Join-Path $env:SystemRoot 'Temp') }
    $total = 0
    foreach ($t in ($targets | Select-Object -Unique)) {
        if (-not (Test-Path $t)) { continue }
        $before = [double](Get-ChildItem $t -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        Get-ChildItem $t -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        $after = [double](Get-ChildItem $t -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        $freed = [math]::Max(0, $before - $after); $total += $freed
        '{0,-50} {1,10:N1} Mo libérés' -f $t, ($freed / 1MB)
    }
    ''
    'Total libéré : {0:N1} Mo' -f ($total / 1MB)
    if (-not (Test-DiagAdmin)) { 'Astuce : relancez l’’outil en administrateur pour nettoyer aussi C:\Windows\Temp.' }
}
Add-DiagAction 'Réparations' 'Analyse SFC /scannow' 'Vérifie et répare les fichiers système (10 à 20 min).' -Admin `
    -Confirm 'Lancer sfc /scannow ? L’’analyse peut durer 10 à 20 minutes.' {
    Invoke-Native sfc.exe @('/scannow') -Unicode
}
Add-DiagAction 'Réparations' 'Réparer l’’image Windows (DISM)' 'DISM /Online /Cleanup-Image /RestoreHealth (nécessite Internet ou WSUS).' -Admin `
    -Confirm 'Lancer DISM /RestoreHealth ? L’’opération peut durer 15 à 30 minutes.' {
    Invoke-Native dism.exe @('/Online', '/Cleanup-Image', '/RestoreHealth')
}
Add-DiagAction 'Réparations' 'Réinitialiser Windows Update' 'Arrête les services, renomme SoftwareDistribution et catroot2, redémarre les services.' -Admin `
    -Confirm 'Réinitialiser les composants Windows Update ? L’’historique local des mises à jour sera vidé.' {
    $svcs = 'wuauserv', 'bits', 'cryptsvc', 'msiserver'
    foreach ($s in $svcs) { "Arrêt de $s..."; Stop-Service -Name $s -Force -ErrorAction SilentlyContinue }
    foreach ($d in (Join-Path $env:SystemRoot 'SoftwareDistribution'), (Join-Path $env:SystemRoot 'System32\catroot2')) {
        $old = "$d.old"
        if (Test-Path $old) { Remove-Item $old -Recurse -Force -ErrorAction SilentlyContinue }
        if (Test-Path $d) {
            try { Rename-Item -Path $d -NewName (Split-Path $old -Leaf) -ErrorAction Stop; "Renommé : $d -> $old" }
            catch { "[ERREUR] Impossible de renommer $d : $($_.Exception.Message)" }
        }
    }
    foreach ($s in 'cryptsvc', 'bits', 'wuauserv') { "Démarrage de $s..."; Start-Service -Name $s -ErrorAction SilentlyContinue }
    ''
    'Composants Windows Update réinitialisés. Relancez une recherche de mises à jour.'
}
Add-DiagAction 'Réparations' 'Redémarrer l’’Explorateur Windows' 'Relance explorer.exe de la session courante (barre des tâches figée...).' `
    -Confirm 'Redémarrer l’’Explorateur Windows de cette session ?' {
    $sid = (Get-Process -Id $PID).SessionId
    Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid } | Stop-Process -Force
    Start-Sleep -Seconds 3
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid })) { Start-Process explorer.exe }
    'Explorateur redémarré.'
}
Add-DiagAction 'Réparations' 'Réparer le canal sécurisé' 'nltest /sc_reset : réinitialise le canal sécurisé avec le domaine.' -Admin `
    -Confirm 'Réinitialiser le canal sécurisé avec le domaine ?' {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if (-not $cs.PartOfDomain) { 'Ce poste n’’est pas membre d’’un domaine Active Directory.'; return }
    Invoke-Native nltest.exe @("/sc_reset:$($cs.Domain)")
    ''
    'Si l’’échec persiste : Reset-ComputerMachinePassword -Credential DOMAINE\admin (PowerShell 5.1), ou sortie/réintégration au domaine.'
}
Add-DiagAction 'Réparations' 'Analyse du disque système (chkdsk /scan)' 'Analyse en ligne, sans redémarrage ni verrouillage du volume.' -Admin `
    -Confirm 'Lancer chkdsk /scan sur le disque système ?' {
    Invoke-Native chkdsk.exe @($env:SystemDrive, '/scan')
}

# ---------------------------------------------- Outils
Add-DiagAction 'Outils Windows' 'Gestionnaire des tâches'        'taskmgr'          -Launch { Start-Process taskmgr.exe }
Add-DiagAction 'Outils Windows' 'Observateur d’’événements'       'eventvwr.msc'     -Launch { Start-Process eventvwr.msc }
Add-DiagAction 'Outils Windows' 'Services'                       'services.msc'     -Launch { Start-Process services.msc }
Add-DiagAction 'Outils Windows' 'Gestion de l’’ordinateur'        'compmgmt.msc'     -Launch { Start-Process compmgmt.msc }
Add-DiagAction 'Outils Windows' 'Gestionnaire de périphériques'  'devmgmt.msc'      -Launch { Start-Process devmgmt.msc }
Add-DiagAction 'Outils Windows' 'Connexions réseau'              'ncpa.cpl'         -Launch { Start-Process ncpa.cpl }
Add-DiagAction 'Outils Windows' 'Programmes et fonctionnalités'  'appwiz.cpl'       -Launch { Start-Process appwiz.cpl }
Add-DiagAction 'Outils Windows' 'Imprimantes'                    'control printers' -Launch { Start-Process control.exe -ArgumentList 'printers' }
Add-DiagAction 'Outils Windows' 'Informations système'           'msinfo32'         -Launch { Start-Process msinfo32.exe }
Add-DiagAction 'Outils Windows' 'Utilisateurs et groupes locaux' 'lusrmgr.msc'      -Launch { Start-Process lusrmgr.msc }
Add-DiagAction 'Outils Windows' 'Assistance rapide'              'Quick Assist'     -Launch { try { Start-Process 'ms-quick-assist:' -ErrorAction Stop } catch { Start-Process quickassist.exe } }
Add-DiagAction 'Outils Windows' 'Invite de commandes (admin)'    'cmd en administrateur'        -Launch { Start-Process cmd.exe -Verb RunAs }
Add-DiagAction 'Outils Windows' 'PowerShell (admin)'             'PowerShell en administrateur' -Launch { Start-Process powershell.exe -Verb RunAs }

# =================================================================================================
#  RAPPORT HTML
# =================================================================================================
$ReportScript = {
    param($Path, $Version)
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $sections = New-Object System.Collections.Generic.List[object]
    function Add-ReportSection([string]$Name, [scriptblock]$Body) {
        "  - $Name"
        $txt = try { (& $Body *>&1 | ForEach-Object { ConvertTo-DiagLine $_ }) -join "`r`n" } catch { "Erreur : $($_.Exception.Message)" }
        $sections.Add([pscustomobject]@{ Name = $Name; Text = $txt })
    }

    'Collecte des informations :'
    '  - Bilan de santé'
    $h = Get-DiagHealth
    $labels = Get-DiagHealthLabels
    Add-ReportSection 'Informations système'          { Get-DiagSystemInfo | Out-List }
    Add-ReportSection 'Disques'                       { Get-DiagDisks }
    Add-ReportSection 'Configuration réseau'          { Get-DiagIPConfig }
    Add-ReportSection 'Test de connectivité'          { Invoke-DiagConnectivity }
    Add-ReportSection 'Services automatiques arrêtés' { Get-DiagStoppedServices | Out-Table }
    Add-ReportSection 'Erreurs critiques (24 h)'      { Get-DiagRecentErrors -Hours 24 | Out-Table }
    Add-ReportSection 'Arrêts inattendus (30 j)'      { Get-DiagCrashes -Days 30 }
    Add-ReportSection 'Windows Update'                { Get-DiagUpdates }
    Add-ReportSection 'Sécurité'                      { Get-DiagSecurity }
    Add-ReportSection 'Imprimantes'                   { Get-DiagPrinters }
    Add-ReportSection 'Périphériques en erreur'       { Get-DiagDeviceErrors | Out-Table }
    Add-ReportSection 'Programmes au démarrage'       { Get-DiagStartup | Out-Table }

    $colors = @{ ok = '#16a34a'; warn = '#d97706'; bad = '#dc2626'; info = '#64748b' }
    $words  = @{ ok = 'OK'; warn = 'À surveiller'; bad = 'Problème'; info = 'Info' }
    $rows = foreach ($k in $labels.Keys) {
        $c = $h.$k
        "<tr><td>$(& $enc $labels[$k])</td><td><span class='badge' style='background:$($colors[$c.Status])'>$($words[$c.Status])</span></td><td><b>$(& $enc $c.Value)</b></td><td class='muted'>$(& $enc $c.Detail)</td></tr>"
    }
    $secHtml = foreach ($s in $sections) { "<details open><summary>$(& $enc $s.Name)</summary><pre>$(& $enc $s.Text)</pre></details>" }
    $now  = Get-Date -Format 'dd/MM/yyyy à HH:mm'
    $user = & $enc "$env:USERDOMAIN\$env:USERNAME"
    $html = @"
<!DOCTYPE html>
<html lang="fr"><head><meta charset="utf-8"><title>Diagnostic $env:COMPUTERNAME</title>
<style>
body{font-family:'Segoe UI',system-ui,sans-serif;background:#f1f5f9;color:#0f172a;margin:0;padding:32px}
.wrap{max-width:1150px;margin:0 auto}
h1{margin:0 0 4px;font-size:26px}
h2{font-size:17px;margin:28px 0 10px;color:#334155}
.sub{color:#64748b;margin:0}
table{width:100%;border-collapse:collapse;background:#fff;border-radius:10px;overflow:hidden;box-shadow:0 1px 2px rgba(0,0,0,.06)}
td{padding:10px 14px;border-bottom:1px solid #e2e8f0;vertical-align:top;font-size:14px}
.badge{color:#fff;border-radius:999px;padding:2px 10px;font-size:12px;font-weight:600;white-space:nowrap}
.muted{color:#64748b}
details{background:#fff;border-radius:10px;margin-bottom:10px;box-shadow:0 1px 2px rgba(0,0,0,.06)}
summary{padding:12px 16px;font-weight:600;cursor:pointer}
pre{margin:0;padding:14px 16px;background:#0f172a;color:#e2e8f0;font-family:'Cascadia Mono',Consolas,monospace;font-size:12px;overflow-x:auto;border-radius:0 0 10px 10px;white-space:pre}
footer{color:#94a3b8;font-size:12px;margin-top:24px;text-align:center}
@media print{body{background:#fff;padding:0}details,table{box-shadow:none;border:1px solid #e2e8f0}pre{background:#f8fafc;color:#0f172a;white-space:pre-wrap}}
</style></head><body><div class="wrap">
<h1>Rapport de diagnostic - $env:COMPUTERNAME</h1>
<p class="sub">Généré le $now par $user</p>
<h2>Bilan de santé</h2>
<table>$($rows -join "`n")</table>
<h2>Détails</h2>
$($secHtml -join "`n")
<footer>DiagTool N1/N2 v$Version</footer>
</div></body></html>
"@
    [System.IO.File]::WriteAllText($Path, $html, (New-Object System.Text.UTF8Encoding $true))
    ''
    "Rapport enregistré : $Path"
}

# =================================================================================================
#  INTERFACE GRAPHIQUE
# =================================================================================================
function ConvertTo-XmlText([string]$s) { [System.Security.SecurityElement]::Escape($s) }

$HealthLabels = Get-DiagHealthLabels

# --- Cartes du bilan de santé
$cardTpl = @'
<Border x:Name="Card_%K%" Background="White" CornerRadius="10" BorderBrush="#E2E8F0" BorderThickness="1" Padding="12,10" Margin="4,0">
  <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
    <Ellipse x:Name="Dot_%K%" Width="10" Height="10" Fill="#CBD5E1" VerticalAlignment="Top" Margin="0,5,8,0"/>
    <StackPanel Grid.Column="1">
      <TextBlock Text="%T%" Foreground="#64748B" FontSize="12" TextTrimming="CharacterEllipsis"/>
      <TextBlock x:Name="Val_%K%" Text="…" FontSize="14" FontWeight="SemiBold" Foreground="#0F172A" TextTrimming="CharacterEllipsis"/>
    </StackPanel>
  </Grid>
</Border>
'@
$cardsXaml = ($HealthLabels.Keys | ForEach-Object { $cardTpl.Replace('%K%', $_).Replace('%T%', (ConvertTo-XmlText $HealthLabels[$_])) }) -join "`n"

# --- Boutons d'action, groupés par catégorie
$btnTpl = '<Button x:Name="Act%I%" Style="{StaticResource ActionBtn}" ToolTip="%D%"><Grid><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions><TextBlock Text="%N%" TextWrapping="Wrap" VerticalAlignment="Center"/>%B%</Grid></Button>'
$badgeAdmin = '<Border Grid.Column="1" Background="#FEF3C7" CornerRadius="4" Padding="5,1" Margin="6,0,0,0" VerticalAlignment="Center"><TextBlock Text="ADMIN" FontSize="10" FontWeight="Bold" Foreground="#B45309"/></Border>'
$badgeTool  = '<Border Grid.Column="1" Background="#F1F5F9" CornerRadius="4" Padding="5,1" Margin="6,0,0,0" VerticalAlignment="Center"><TextBlock Text="OUVRIR" FontSize="10" FontWeight="Bold" Foreground="#64748B"/></Border>'
$categories = @($script:Actions | ForEach-Object { $_.Category } | Select-Object -Unique)
$sbActions = New-Object System.Text.StringBuilder
for ($c = 0; $c -lt $categories.Count; $c++) {
    [void]$sbActions.Append("<Expander x:Name=`"Cat$c`" IsExpanded=`"True`" Margin=`"2,2,2,8`"><Expander.Header><TextBlock Text=`"$(ConvertTo-XmlText $categories[$c].ToUpper())`" FontWeight=`"Bold`" FontSize=`"11.5`" Foreground=`"#475569`"/></Expander.Header><StackPanel Margin=`"0,4,0,0`">")
    for ($i = 0; $i -lt $script:Actions.Count; $i++) {
        $a = $script:Actions[$i]
        if ($a.Category -ne $categories[$c]) { continue }
        $tip = $a.Description
        if ($a.Admin) { $tip += "`nNécessite les droits administrateur." }
        if ($a.Target -ne 'none') { $tip += "`nUtilise le champ « Cible » en haut de la console." }
        $badge = if ($a.Launch) { $badgeTool } elseif ($a.Admin) { $badgeAdmin } else { '' }
        [void]$sbActions.Append($btnTpl.Replace('%I%', "$i").Replace('%D%', (ConvertTo-XmlText $tip).Replace("`n", '&#10;')).Replace('%N%', (ConvertTo-XmlText $a.Name)).Replace('%B%', $badge))
    }
    [void]$sbActions.Append('</StackPanel></Expander>')
}

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DiagTool N1/N2" Width="1340" Height="860" MinWidth="1080" MinHeight="680"
        WindowStartupLocation="CenterScreen" Background="#F1F5F9" FontFamily="Segoe UI" FontSize="13"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <Style x:Key="ActionBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#1E293B"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="Margin" Value="0,1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#EFF6FF"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Background" Value="#DBEAFE"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ToolBtn" TargetType="Button">
      <Setter Property="Background" Value="White"/>
      <Setter Property="Foreground" Value="#1E293B"/>
      <Setter Property="BorderBrush" Value="#CBD5E1"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#F1F5F9"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Background" Value="#E2E8F0"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PrimaryBtn" TargetType="Button" BasedOn="{StaticResource ToolBtn}">
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="BorderBrush" Value="#2563EB"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#1D4ED8"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Background" Value="#1E40AF"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="BorderBrush" Value="#CBD5E1"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
  </Window.Resources>

  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- En-tête -->
    <Grid Grid.Row="0" Margin="0,0,0,12">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel>
        <TextBlock Text="Outil de diagnostic N1 / N2" FontSize="22" FontWeight="SemiBold" Foreground="#0F172A"/>
        <TextBlock x:Name="SubTitle" Foreground="#64748B" Margin="0,2,0,0"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
        <Border x:Name="AdminBadge" CornerRadius="12" Padding="10,4" Margin="0,0,8,0" VerticalAlignment="Center">
          <TextBlock x:Name="AdminText" FontWeight="SemiBold" FontSize="12"/>
        </Border>
        <Button x:Name="ElevateBtn" Content="Relancer en administrateur" Style="{StaticResource ToolBtn}" Margin="0,0,8,0"/>
        <Button x:Name="RefreshBtn" Content="Actualiser le bilan" Style="{StaticResource PrimaryBtn}"/>
      </StackPanel>
    </Grid>

    <!-- Bilan de santé -->
    <UniformGrid Grid.Row="1" Rows="1" Margin="-4,0,-4,12">
%CARDS%
    </UniformGrid>

    <!-- Zone principale -->
    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions><ColumnDefinition Width="320"/><ColumnDefinition Width="12"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

      <Border Background="White" CornerRadius="10" BorderBrush="#E2E8F0" BorderThickness="1">
        <DockPanel>
          <Border DockPanel.Dock="Top" Padding="10" BorderBrush="#E2E8F0" BorderThickness="0,0,0,1">
            <Grid>
              <TextBox x:Name="SearchBox" Style="{StaticResource Field}"/>
              <TextBlock x:Name="SearchHint" Text="Rechercher une action…" Foreground="#94A3B8" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid>
          </Border>
          <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="6,4">
            <StackPanel>
%ACTIONS%
            </StackPanel>
          </ScrollViewer>
        </DockPanel>
      </Border>

      <Border Grid.Column="2" Background="White" CornerRadius="10" BorderBrush="#E2E8F0" BorderThickness="1">
        <DockPanel>
          <Border DockPanel.Dock="Top" Padding="10" BorderBrush="#E2E8F0" BorderThickness="0,0,0,1">
            <DockPanel>
              <StackPanel Orientation="Horizontal" DockPanel.Dock="Left" VerticalAlignment="Center">
                <TextBlock Text="Cible" VerticalAlignment="Center" Foreground="#475569" Margin="0,0,6,0"/>
                <TextBox x:Name="TargetBox" Width="200" Style="{StaticResource Field}" Text="www.google.fr"
                         ToolTip="Nom d’hôte ou adresse IP utilisé par Ping, Traceroute, DNS et Test de port"/>
                <TextBlock Text="Port" VerticalAlignment="Center" Foreground="#475569" Margin="12,0,6,0"/>
                <TextBox x:Name="PortBox" Width="70" Style="{StaticResource Field}" Text="443"
                         ToolTip="Laisser vide pour tester les ports courants (DNS, HTTP, HTTPS, SMB, RDP, WinRM, impression...)"/>
              </StackPanel>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="CopyBtn" Content="Copier" Style="{StaticResource ToolBtn}" Margin="0,0,6,0"/>
                <Button x:Name="ClearBtn" Content="Effacer" Style="{StaticResource ToolBtn}" Margin="0,0,6,0"/>
                <Button x:Name="SaveLogBtn" Content="Enregistrer le journal" Style="{StaticResource ToolBtn}" Margin="0,0,6,0"/>
                <Button x:Name="ReportBtn" Content="Rapport HTML complet" Style="{StaticResource PrimaryBtn}"/>
              </StackPanel>
            </DockPanel>
          </Border>
          <Border Background="#0F172A" CornerRadius="8" Margin="10">
            <TextBox x:Name="OutputBox" Background="Transparent" Foreground="#E2E8F0" CaretBrush="#E2E8F0"
                     FontFamily="Cascadia Mono, Consolas" FontSize="12.5" IsReadOnly="True" BorderThickness="0" Padding="12"
                     TextWrapping="NoWrap" AcceptsReturn="True" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
          </Border>
        </DockPanel>
      </Border>
    </Grid>

    <!-- Barre d'état -->
    <Grid Grid.Row="3" Margin="2,10,2,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <ProgressBar x:Name="Progress" Width="140" Height="6" IsIndeterminate="True" Visibility="Collapsed" Margin="0,0,10,0" VerticalAlignment="Center"/>
      <TextBlock x:Name="StatusText" Grid.Column="1" Text="Prêt" Foreground="#475569" VerticalAlignment="Center"/>
      <Button x:Name="StopBtn" Grid.Column="2" Content="Arrêter l’action" Style="{StaticResource ToolBtn}" IsEnabled="False"/>
    </Grid>
  </Grid>
</Window>
'@.Replace('%CARDS%', $cardsXaml).Replace('%ACTIONS%', $sbActions.ToString())

# --- Chargement de l'interface -------------------------------------------------------------------
try {
    $script:Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
}
catch {
    [System.Windows.MessageBox]::Show("Erreur au chargement de l’interface :`n$($_.Exception.Message)", 'DiagTool', 'OK', 'Error') | Out-Null
    return
}

$ui = @{}
foreach ($n in 'SubTitle', 'AdminBadge', 'AdminText', 'ElevateBtn', 'RefreshBtn', 'SearchBox', 'SearchHint', 'TargetBox', 'PortBox',
               'CopyBtn', 'ClearBtn', 'SaveLogBtn', 'ReportBtn', 'OutputBox', 'Progress', 'StatusText', 'StopBtn') {
    $ui[$n] = $script:Window.FindName($n)
}
foreach ($k in $HealthLabels.Keys) { foreach ($p in 'Card', 'Dot', 'Val') { $ui["${p}_$k"] = $script:Window.FindName("${p}_$k") } }

$bc = New-Object System.Windows.Media.BrushConverter
$script:StatusBrush = @{
    ok = $bc.ConvertFromString('#16A34A'); warn = $bc.ConvertFromString('#F59E0B'); bad = $bc.ConvertFromString('#DC2626')
    info = $bc.ConvertFromString('#64748B'); wait = $bc.ConvertFromString('#CBD5E1')
}

$script:IsAdmin    = Test-DiagAdmin
$script:Jobs       = New-Object System.Collections.ArrayList
$script:CurrentJob = $null
$script:Busy       = $false
$script:HealthJob  = $null

# --- Fonctions d'interface -----------------------------------------------------------------------
function Write-Console([string]$Text) {
    $ui.OutputBox.AppendText($Text + "`r`n")
    $ui.OutputBox.ScrollToEnd()
}

function Write-ActionHeader([string]$Title) {
    $line = '─' * 90
    Write-Console ''
    Write-Console $line
    Write-Console ('  {0}    [{1:HH:mm:ss}]' -f $Title, (Get-Date))
    Write-Console $line
}

function Set-Busy([bool]$IsBusy, [string]$Text) {
    $script:Busy = $IsBusy
    $ui.Progress.Visibility = if ($IsBusy) { 'Visible' } else { 'Collapsed' }
    $ui.StopBtn.IsEnabled = $IsBusy
    if ($Text) { $ui.StatusText.Text = $Text }
}

function Show-Message([string]$Text, [string]$Icon = 'Information', [string]$Buttons = 'OK') {
    [System.Windows.MessageBox]::Show($script:Window, $Text, 'DiagTool', $Buttons, $Icon)
}

function Restart-Elevated {
    if (-not $PSCommandPath) { Show-Message 'Relance automatique impossible : enregistrez le script dans un fichier .ps1 puis lancez-le en administrateur.' 'Warning' | Out-Null; return }
    $exe = (Get-Process -Id $PID).Path
    try {
        Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`"" -Verb RunAs -ErrorAction Stop
        $script:Window.Close()
    }
    catch { $ui.StatusText.Text = 'Élévation annulée.' }
}

function Start-DiagJob {
    param([string]$Title, [scriptblock]$Script, [hashtable]$Params = @{}, [switch]$Raw, [scriptblock]$OnComplete)
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Wrapper.ToString()).AddArgument($Helpers.ToString()).AddArgument($Script.ToString()).AddArgument($Params).AddArgument([bool]$Raw)
    $in  = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $in.Complete()
    $out = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $job = [pscustomobject]@{
        Title = $Title; PS = $ps; Runspace = $rs; Out = $out; Index = 0; Raw = [bool]$Raw
        Params = $Params; OnComplete = $OnComplete; Async = $null; Started = Get-Date; Stopped = $false
    }
    $job.Async = $ps.BeginInvoke($in, $out)
    [void]$script:Jobs.Add($job)
    if (-not $Raw) { $script:CurrentJob = $job; Set-Busy $true "En cours : $Title..." }
    $script:Timer.Start()
    $job
}

function Complete-DiagJob($job) {
    $err = $null
    try { [void]$job.PS.EndInvoke($job.Async) }
    catch {
        $err = $_.Exception.Message
        if ($_.Exception.InnerException) { $err = $_.Exception.InnerException.Message }
    }
    if (-not $job.Raw) {
        $sb = New-Object System.Text.StringBuilder
        while ($job.Index -lt $job.Out.Count) { [void]$sb.AppendLine([string]$job.Out[$job.Index]); $job.Index++ }
        if ($sb.Length) { $ui.OutputBox.AppendText($sb.ToString()) }
        $elapsed = ((Get-Date) - $job.Started).TotalSeconds
        if ($job.Stopped)  { Write-Console ''; Write-Console '■ Action interrompue.' }
        elseif ($err)      { Write-Console "[ERREUR] $err" ; Write-Console ('✖ Terminé avec erreur ({0:N1} s)' -f $elapsed) }
        else               { Write-Console ''; Write-Console ('✔ Terminé en {0:N1} s' -f $elapsed) }
        $ui.OutputBox.ScrollToEnd()
    }
    try { $job.PS.Dispose(); $job.Runspace.Dispose() } catch { }
    $script:Jobs.Remove($job)
    if (-not $job.Raw) { $script:CurrentJob = $null; Set-Busy $false ('Terminé : {0}' -f $job.Title) }
    if ($job.OnComplete -and -not $job.Stopped) {
        try { & $job.OnComplete $job } catch { Write-Console "[ERREUR] $($_.Exception.Message)" }
    }
}

function Update-HealthCards($h) {
    foreach ($k in $HealthLabels.Keys) {
        $c = $h.$k
        if (-not $c) { continue }
        $ui["Dot_$k"].Fill = $script:StatusBrush[$c.Status]
        $ui["Val_$k"].Text = $c.Value
        $ui["Card_$k"].ToolTip = if ($c.Detail) { $c.Detail } else { $c.Value }
    }
}

function Start-HealthRefresh {
    if ($script:HealthJob) { return }
    foreach ($k in $HealthLabels.Keys) { $ui["Dot_$k"].Fill = $script:StatusBrush.wait; $ui["Val_$k"].Text = '…' }
    $ui.RefreshBtn.IsEnabled = $false
    $script:HealthJob = Start-DiagJob -Title 'Bilan de santé' -Raw -Script { Get-DiagHealth } -OnComplete {
        param($job)
        $h = $job.Out | Select-Object -Last 1
        if ($h) { Update-HealthCards $h }
        if (-not $script:Busy) { $ui.StatusText.Text = 'Bilan actualisé à {0:HH:mm:ss} - survolez une carte pour le détail.' -f (Get-Date) }
    }
}

function Invoke-UiAction($a) {
    if ($a.Launch) {
        try { & $a.Launch; $ui.StatusText.Text = "Ouverture : $($a.Name)" }
        catch { Write-Console "[ERREUR] Impossible d’ouvrir $($a.Name) : $($_.Exception.Message)" }
        return
    }
    if ($script:Busy) { $ui.StatusText.Text = 'Une action est déjà en cours : patientez ou cliquez sur « Arrêter l’’action ».'; return }
    if ($a.Admin -and -not $script:IsAdmin) {
        $r = Show-Message "« $($a.Name) » nécessite les droits administrateur.`n`nRelancer l’outil en tant qu’administrateur ?" 'Warning' 'YesNo'
        if ("$r" -eq 'Yes') { Restart-Elevated }
        return
    }
    $params = @{}
    $title = $a.Name
    if ($a.Target -ne 'none') {
        $t = $ui.TargetBox.Text.Trim()
        if (-not $t -or $t -notmatch '^[A-Za-z0-9\.\-_:]+$') { Show-Message 'Renseignez une cible valide (nom d’’hôte ou adresse IP) dans le champ « Cible ».' 'Warning' | Out-Null; $ui.TargetBox.Focus() | Out-Null; return }
        $params.Target = $t
        $title = "$($a.Name) - $t"
        if ($a.Target -eq 'hostport') {
            $p = $ui.PortBox.Text.Trim()
            if ($p -and ($p -notmatch '^\d{1,5}$' -or [int]$p -lt 1 -or [int]$p -gt 65535)) { Show-Message 'Port invalide (1 à 65535), ou laissez vide pour tester les ports courants.' 'Warning' | Out-Null; return }
            $params.Port = $p
            if ($p) { $title += ":$p" }
        }
    }
    if ($a.Confirm) {
        $r = Show-Message $a.Confirm 'Question' 'YesNo'
        if ("$r" -ne 'Yes') { return }
    }
    Write-ActionHeader $title
    [void](Start-DiagJob -Title $a.Name -Script $a.Script -Params $params)
}

# --- Minuteur : remonte la sortie des actions en temps réel ---------------------------------------
$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:Timer.Add_Tick({
    try {
        foreach ($job in @($script:Jobs)) {
            if (-not $job.Raw -and $job.Index -lt $job.Out.Count) {
                $sb = New-Object System.Text.StringBuilder
                while ($job.Index -lt $job.Out.Count) { [void]$sb.AppendLine([string]$job.Out[$job.Index]); $job.Index++ }
                $ui.OutputBox.AppendText($sb.ToString())
                $ui.OutputBox.ScrollToEnd()
            }
            if ($job.Async.IsCompleted) {
                if ($job -eq $script:HealthJob) { $script:HealthJob = $null; $ui.RefreshBtn.IsEnabled = $true }
                Complete-DiagJob $job
            }
        }
        if ($script:Jobs.Count -eq 0) { $script:Timer.Stop() }
    }
    catch { Write-Console "[ERREUR interne] $($_.Exception.Message)" }
})

# --- Câblage des boutons d'action -----------------------------------------------------------------
$script:ActionButtons = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $script:Actions.Count; $i++) {
    $btn = $script:Window.FindName("Act$i")
    $btn.Tag = $script:Actions[$i]
    $btn.Add_Click({ Invoke-UiAction $this.Tag })
    $catIndex = [array]::IndexOf($categories, $script:Actions[$i].Category)
    $script:ActionButtons.Add([pscustomobject]@{ Button = $btn; Action = $script:Actions[$i]; Expander = $script:Window.FindName("Cat$catIndex") })
}

# --- Recherche d'action
$ui.SearchBox.Add_TextChanged({
    $q = $ui.SearchBox.Text.Trim()
    $ui.SearchHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }
    foreach ($ab in $script:ActionButtons) {
        $match = (-not $q) -or ($ab.Action.Name.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
                 ($ab.Action.Description.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0)
        $ab.Button.Visibility = if ($match) { 'Visible' } else { 'Collapsed' }
    }
    for ($c = 0; $c -lt $categories.Count; $c++) {
        $exp = $script:Window.FindName("Cat$c")
        $any = @($script:ActionButtons | Where-Object { $_.Expander -eq $exp -and $_.Button.Visibility -eq 'Visible' }).Count -gt 0
        $exp.Visibility = if ($any) { 'Visible' } else { 'Collapsed' }
        if ($q -and $any) { $exp.IsExpanded = $true }
    }
})

# --- Barre d'outils de la console
$ui.CopyBtn.Add_Click({
    if ($ui.OutputBox.Text) { [System.Windows.Clipboard]::SetText($ui.OutputBox.Text); $ui.StatusText.Text = 'Journal copié dans le presse-papiers.' }
})
$ui.ClearBtn.Add_Click({ $ui.OutputBox.Clear(); $ui.StatusText.Text = 'Console effacée.' })
$ui.SaveLogBtn.Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Fichier texte (*.txt)|*.txt'
    $dlg.FileName = 'Journal_{0}_{1:yyyyMMdd_HHmm}.txt' -f $env:COMPUTERNAME, (Get-Date)
    $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop')
    if ($dlg.ShowDialog($script:Window) -eq $true) {
        [System.IO.File]::WriteAllText($dlg.FileName, $ui.OutputBox.Text, (New-Object System.Text.UTF8Encoding $true))
        $ui.StatusText.Text = "Journal enregistré : $($dlg.FileName)"
    }
})
$ui.ReportBtn.Add_Click({
    if ($script:Busy) { $ui.StatusText.Text = 'Une action est déjà en cours.'; return }
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Page HTML (*.html)|*.html'
    $dlg.FileName = 'Diagnostic_{0}_{1:yyyyMMdd_HHmm}.html' -f $env:COMPUTERNAME, (Get-Date)
    $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop')
    if ($dlg.ShowDialog($script:Window) -ne $true) { return }
    Write-ActionHeader 'Rapport HTML complet'
    [void](Start-DiagJob -Title 'Rapport HTML complet' -Script $ReportScript -Params @{ Path = $dlg.FileName; Version = $AppVersion } -OnComplete {
        param($job)
        if (Test-Path -LiteralPath $job.Params.Path) { Start-Process $job.Params.Path }
    })
})

$ui.StopBtn.Add_Click({
    $j = $script:CurrentJob
    if ($j) { $j.Stopped = $true; [void]$j.PS.BeginStop($null, $null); $ui.StatusText.Text = 'Arrêt demandé...' }
})
$ui.RefreshBtn.Add_Click({ Start-HealthRefresh })
$ui.ElevateBtn.Add_Click({ Restart-Elevated })

# --- En-tête : poste, compte, élévation ------------------------------------------------------------
$osCaption = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption
$ui.SubTitle.Text = "$env:COMPUTERNAME  •  $env:USERDOMAIN\$env:USERNAME  •  $osCaption  •  v$AppVersion"
$script:Window.Title = "DiagTool N1/N2 - $env:COMPUTERNAME"
if ($script:IsAdmin) {
    $ui.AdminBadge.Background = $bc.ConvertFromString('#DCFCE7'); $ui.AdminText.Foreground = $bc.ConvertFromString('#166534')
    $ui.AdminText.Text = 'Administrateur'; $ui.ElevateBtn.Visibility = 'Collapsed'
}
else {
    $ui.AdminBadge.Background = $bc.ConvertFromString('#FEF3C7'); $ui.AdminText.Foreground = $bc.ConvertFromString('#92400E')
    $ui.AdminText.Text = 'Utilisateur standard'
}

Write-Console "DiagTool N1/N2 v$AppVersion - $env:COMPUTERNAME"
Write-Console 'Choisissez une action dans le panneau de gauche ; le résultat s’’affiche ici.'
Write-Console '  • ADMIN  : action nécessitant les droits administrateur'
Write-Console '  • OUVRIR : lance une console Windows'
Write-Console '  • Les réparations demandent toujours une confirmation.'

# Avertissement si l'outil tourne sous un autre compte que la session ouverte (élévation avec un compte admin)
try {
    $sid = (Get-Process -Id $PID).SessionId
    $exp = Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop | Where-Object { $_.SessionId -eq $sid } | Select-Object -First 1
    if ($exp) {
        $o = Invoke-CimMethod -InputObject $exp -MethodName GetOwner -ErrorAction Stop
        $sessionUser = "$($o.Domain)\$($o.User)"
        if ($o.User -and $sessionUser -ne "$env:USERDOMAIN\$env:USERNAME") {
            Write-Console ''
            Write-Console "[ATTENTION] L’outil tourne sous « $env:USERDOMAIN\$env:USERNAME » alors que la session ouverte est celle de « $sessionUser »."
            Write-Console '            Les infos propres à l’’utilisateur (lecteurs réseau, imprimante par défaut, proxy, TEMP) concernent le compte qui exécute l’’outil.'
        }
    }
} catch { }

$script:Window.Add_ContentRendered({ Start-HealthRefresh })
$script:Window.Add_Closing({
    foreach ($j in @($script:Jobs)) { try { [void]$j.PS.BeginStop($null, $null) } catch { } }
    $script:Timer.Stop()
})

[void]$script:Window.ShowDialog()
