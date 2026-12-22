#requires -Version 5.1
<#
  Spotify Desktop Widget
  Riproduzione, shuffle e ripeti: API "Global System Media Transport Controls"
  di Windows 10/11, nessun login. Basta che Spotify sia aperto.
  "Mi piace" e playlist: Spotify Web API, con login fatto una volta per PC
  (menu tasto destro > Collega account Spotify).
  Avvio: doppio click su "Avvia widget.vbs"
  Test da console: powershell -ExecutionPolicy Bypass -File SpotifyWidget.ps1 -Test
                   powershell -ExecutionPolicy Bypass -File SpotifyWidget.ps1 -ApiTest
#>
param([switch]$Test, [string]$Snapshot, [switch]$ApiTest)

$ErrorActionPreference = 'Stop'

# --- Istanza singola --------------------------------------------------------
$created = $false
$script:Mutex = New-Object System.Threading.Mutex($true, 'Local\SpotifyDesktopWidget', [ref]$created)
if (-not $created -and -not $Test -and -not $Snapshot -and -not $ApiTest) { exit }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Runtime.WindowsRuntime, System.Windows.Forms, System.Drawing

# --- WinRT ------------------------------------------------------------------
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Media.MediaPlaybackAutoRepeatMode, Windows.Media, ContentType = WindowsRuntime]

$script:AsTaskGeneric = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
} | Select-Object -First 1

$null = [Windows.Storage.Streams.IInputStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
$script:AsStreamForRead = [System.IO.WindowsRuntimeStreamExtensions].GetMethod('AsStreamForRead', [type[]]@([Windows.Storage.Streams.IInputStream]))

function Wait-WinRt($Operation, [type]$ResultType, [int]$TimeoutMs = 3000) {
    $task = $script:AsTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    if ($task.Wait($TimeoutMs)) { return $task.Result }
    return $null
}

$MgrType   = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]
$PropsType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties]
$StreamType = [Windows.Storage.Streams.IRandomAccessStreamWithContentType]

$script:Manager = Wait-WinRt ($MgrType::RequestAsync()) $MgrType 5000

function Get-SpotifySession {
    if (-not $script:Manager) { return $null }
    foreach ($s in $script:Manager.GetSessions()) {
        if ($s.SourceAppUserModelId -match 'spotify') { return $s }
    }
    return $null
}

function Get-Cover($Props) {
    if (-not $Props -or -not $Props.Thumbnail) { return $null }
    $ras = Wait-WinRt ($Props.Thumbnail.OpenReadAsync()) $StreamType 2000
    if (-not $ras) { return $null }
    $src = $script:AsStreamForRead.Invoke($null, @($ras))
    $ms = New-Object System.IO.MemoryStream
    $src.CopyTo($ms); $src.Dispose()
    if ($ms.Length -eq 0) { return $null }
    $ms.Position = 0
    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bmp.StreamSource = $ms
    $bmp.EndInit()
    $bmp.Freeze()
    return $bmp
}

function Get-AverageColor($Bmp) {
    $sx = 16.0 / $Bmp.PixelWidth; $sy = 16.0 / $Bmp.PixelHeight
    $scaled = New-Object System.Windows.Media.Imaging.TransformedBitmap($Bmp, (New-Object System.Windows.Media.ScaleTransform($sx, $sy)))
    $conv = New-Object System.Windows.Media.Imaging.FormatConvertedBitmap($scaled, [System.Windows.Media.PixelFormats]::Bgra32, $null, 0)
    $w = $conv.PixelWidth; $h = $conv.PixelHeight; $stride = $w * 4
    $px = New-Object byte[] ($stride * $h)
    $conv.CopyPixels($px, $stride, 0)
    $r = 0; $g = 0; $b = 0; $n = $w * $h
    for ($i = 0; $i -lt $px.Length; $i += 4) { $b += $px[$i]; $g += $px[$i + 1]; $r += $px[$i + 2] }
    return [System.Windows.Media.Color]::FromRgb([byte]($r / $n), [byte]($g / $n), [byte]($b / $n))
}

function Format-Time([TimeSpan]$t) {
    if ($t.TotalSeconds -lt 0) { $t = [TimeSpan]::Zero }
    return ('{0}:{1:00}' -f [int][math]::Floor($t.TotalMinutes), $t.Seconds)
}

# --- Modalita' test (nessuna UI) --------------------------------------------
if ($Test) {
    "Manager: $([bool]$script:Manager)"
    foreach ($s in $script:Manager.GetSessions()) { "Sessione: $($s.SourceAppUserModelId)" }
    $s = Get-SpotifySession
    if (-not $s) { 'Spotify non trovato tra le sessioni media.'; return }
    $p = Wait-WinRt ($s.TryGetMediaPropertiesAsync()) $PropsType
    $t = $s.GetTimelineProperties()
    "Titolo:  $($p.Title)"
    "Artista: $($p.Artist)"
    "Album:   $($p.AlbumTitle)"
    "Stato:   $($s.GetPlaybackInfo().PlaybackStatus)"
    "Tempo:   $(Format-Time $t.Position) / $(Format-Time $t.EndTime)"
    $c = Get-Cover $p
    if ($c) { "Copertina: $($c.PixelWidth)x$($c.PixelHeight), colore medio $(Get-AverageColor $c)" } else { 'Copertina: nessuna' }
    return
}

# --- Impostazioni -----------------------------------------------------------
$script:SettingsDir  = Join-Path $env:APPDATA 'SpotifyWidget'
$script:SettingsFile = Join-Path $script:SettingsDir 'settings.json'
$script:StartupLnk   = Join-Path ([Environment]::GetFolderPath('Startup')) 'Spotify Widget.lnk'
$script:Settings = [pscustomobject]@{ Left = $null; Top = $null; Topmost = $true }
if (Test-Path $script:SettingsFile) {
    try {
        $loaded = Get-Content $script:SettingsFile -Raw | ConvertFrom-Json
        foreach ($k in 'Left', 'Top', 'Topmost') { if ($null -ne $loaded.$k) { $script:Settings.$k = $loaded.$k } }
    } catch { }
}
function Save-Settings {
    try {
        if (-not (Test-Path $script:SettingsDir)) { New-Item -ItemType Directory $script:SettingsDir | Out-Null }
        $script:Settings | ConvertTo-Json | Set-Content $script:SettingsFile -Encoding UTF8
    } catch { }
}

# --- UI ---------------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Spotify Widget" Width="360" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" ShowInTaskbar="False" UseLayoutRounding="True"
        FontFamily="Segoe UI">
  <Window.Resources>
    <Style x:Key="IconBtn" TargetType="Button">
      <Setter Property="Foreground" Value="#FFB3B3B3"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="Width" Value="34"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="Transparent" CornerRadius="17">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter Property="Foreground" Value="White"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="b" Property="Opacity" Value="0.6"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PlayBtn" TargetType="Button">
      <Setter Property="Foreground" Value="#FF000000"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Width" Value="38"/>
      <Setter Property="Height" Value="38"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="RenderTransformOrigin" Value="0.5,0.5"/>
      <Setter Property="RenderTransform"><Setter.Value><ScaleTransform/></Setter.Value></Setter>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="White" CornerRadius="19">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="1.07" ScaleY="1.07"/></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="ListBtn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="Transparent" CornerRadius="5" Padding="10,7">
              <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#26FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Card" CornerRadius="16" Background="#A0181818" BorderThickness="1">
    <Border.BorderBrush>
      <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
        <GradientStop Color="#66FFFFFF" Offset="0"/>
        <GradientStop Color="#14FFFFFF" Offset="0.5"/>
        <GradientStop Color="#33FFFFFF" Offset="1"/>
      </LinearGradientBrush>
    </Border.BorderBrush>
    <Grid>
    <!-- riflesso del vetro -->
    <Border CornerRadius="15" IsHitTestVisible="False">
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
          <GradientStop Color="#1FFFFFFF" Offset="0"/>
          <GradientStop Color="#05FFFFFF" Offset="0.45"/>
          <GradientStop Color="#00FFFFFF" Offset="1"/>
        </LinearGradientBrush>
      </Border.Background>
    </Border>
    <Grid Margin="12">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>

      <Border x:Name="Cover" Width="100" Height="100" CornerRadius="10" Background="#FF282828"
              VerticalAlignment="Center" Cursor="Hand" ToolTip="Apri Spotify">
        <TextBlock x:Name="CoverIcon" Text="&#xE8D6;" FontFamily="Segoe MDL2 Assets" FontSize="34"
                   Foreground="#FF6A6A6A" HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>

      <Grid Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- titolo + mi piace + aggiungi a playlist -->
        <Grid Margin="0,0,14,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBlock x:Name="TitleText" Text="Spotify" Foreground="White" FontSize="15" FontWeight="SemiBold"
                     TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
          <Button x:Name="LikeBtn" Grid.Column="1" Style="{StaticResource IconBtn}" Content="&#xE006;"
                  FontSize="13" Width="26" Height="26" Margin="4,0,0,0" ToolTip="Aggiungi ai brani che ti piacciono"/>
          <Button x:Name="AddBtn" Grid.Column="2" Style="{StaticResource IconBtn}" Content="&#xE710;"
                  FontSize="13" Width="26" Height="26" ToolTip="Aggiungi a playlist"/>
          <Popup x:Name="PlaylistPopup" PlacementTarget="{Binding ElementName=AddBtn}" Placement="Bottom"
                 StaysOpen="False" AllowsTransparency="True" PopupAnimation="Fade" VerticalOffset="4">
            <Border Background="#F2232323" CornerRadius="8" BorderBrush="#33FFFFFF" BorderThickness="1"
                    Padding="4" Width="250">
              <StackPanel>
                <TextBlock Text="Aggiungi a playlist" Foreground="#FF9A9A9A" FontSize="11.5" Margin="10,5,10,5"/>
                <ScrollViewer MaxHeight="300" VerticalScrollBarVisibility="Auto">
                  <StackPanel x:Name="PlaylistList"/>
                </ScrollViewer>
              </StackPanel>
            </Border>
          </Popup>
        </Grid>
        <TextBlock x:Name="ArtistText" Grid.Row="1" Text="Nessuna riproduzione" Foreground="#FFB3B3B3"
                   FontSize="12.5" TextTrimming="CharacterEllipsis" Margin="0,0,14,0"/>

        <!-- avanzamento con i tempi ai lati -->
        <Grid Grid.Row="2" Margin="0,9,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBlock x:Name="PosText" Text="0:00" Foreground="#FF9A9A9A" FontSize="10.5" MinWidth="24"
                     VerticalAlignment="Center"/>
          <Grid x:Name="Track" Grid.Column="1" Height="12" Margin="7,0" Background="Transparent" Cursor="Hand">
            <Border Height="4" CornerRadius="2" Background="#4DFFFFFF" VerticalAlignment="Center"/>
            <Border x:Name="Fill" Height="4" CornerRadius="2" Background="White" Width="0"
                    HorizontalAlignment="Left" VerticalAlignment="Center"/>
          </Grid>
          <TextBlock x:Name="DurText" Grid.Column="2" Text="0:00" Foreground="#FF9A9A9A" FontSize="10.5"
                     MinWidth="24" TextAlignment="Right" VerticalAlignment="Center"/>
        </Grid>

        <!-- comandi: casuale, precedente, play, successivo, ripeti -->
        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,5,0,0">
          <Button x:Name="ShuffleBtn" Style="{StaticResource IconBtn}" Content="&#xE8B1;" FontSize="13" Width="30"
                  ToolTip="Riproduzione casuale"/>
          <Button x:Name="PrevBtn" Style="{StaticResource IconBtn}" Content="&#xE892;" ToolTip="Precedente"/>
          <Button x:Name="PlayBtn" Style="{StaticResource PlayBtn}" Content="&#xE768;" Margin="6,0"/>
          <Button x:Name="NextBtn" Style="{StaticResource IconBtn}" Content="&#xE893;" ToolTip="Successivo"/>
          <Button x:Name="RepeatBtn" Style="{StaticResource IconBtn}" Content="&#xE8EE;" FontSize="13" Width="30"
                  ToolTip="Ripeti: disattivato"/>
        </StackPanel>
      </Grid>
    </Grid>
    <Button x:Name="CloseBtn" Style="{StaticResource IconBtn}" Content="&#xE711;" FontSize="9"
            Width="20" Height="20" HorizontalAlignment="Right" VerticalAlignment="Top"
            Margin="0,4,4,0" Opacity="0" ToolTip="Nascondi (riaprilo dall'icona vicino all'orologio)"/>
    </Grid>
  </Border>
</Window>
'@

# --- Versione di Windows: Acrylic nativo solo da Windows 11 22H2 (build 22621) --
$script:OsBuild = 0
try { $script:OsBuild = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber } catch { }
$script:UseAcrylic = $script:OsBuild -ge 22621
if ($script:UseAcrylic) {
    # finestra non "layered": la sfocatura e gli angoli (8 px) li disegna Windows
    $xaml = $xaml.Replace('AllowsTransparency="True"', 'AllowsTransparency="False"').
                  Replace('x:Name="Card" CornerRadius="16"', 'x:Name="Card" CornerRadius="8"').
                  Replace('<Border CornerRadius="15" IsHitTestVisible="False">', '<Border CornerRadius="7" IsHitTestVisible="False">')
    $script:TintA = 0x78; $script:TintB = 0x46; $script:IdleA = 0x40
} else {
    $script:TintA = 0xF0; $script:TintB = 0xEA; $script:IdleA = 0xF0
}

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in 'Card', 'Cover', 'CoverIcon', 'TitleText', 'ArtistText', 'CloseBtn', 'Track', 'Fill',
               'PosText', 'DurText', 'PrevBtn', 'PlayBtn', 'NextBtn', 'ShuffleBtn', 'RepeatBtn',
               'LikeBtn', 'AddBtn', 'PlaylistPopup', 'PlaylistList') { $ui[$n] = $window.FindName($n) }
$script:ui = $ui

# --- Effetto vetro -------------------------------------------------------------
# Windows 11 (22H2+): materiale Acrylic nativo. E' DWM a disegnare sfocatura,
# angoli arrotondati e ombra, quindi combaciano sempre.
# Windows 10: niente sfocatura (quella vecchia sfoca sempre un rettangolo e
# sporgerebbe dagli angoli), solo vetro semitrasparente con angoli puliti.
if (-not ('GlassDwm' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class GlassDwm {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    public static int Set(IntPtr hwnd, int attr, int value) { return DwmSetWindowAttribute(hwnd, attr, ref value, 4); }

    // Windows 11 mostra l'Acrylic solo sulla finestra attiva e lo sostituisce con un
    // colore pieno appena perde il focus. Intercetto WM_NCACTIVATE e lo faccio sempre
    // passare come "attivo": cambia solo l'aspetto, non il focus della tastiera.
    delegate IntPtr SubclassProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, IntPtr id, IntPtr data);
    [DllImport("comctl32.dll")] static extern bool SetWindowSubclass(IntPtr hwnd, SubclassProc proc, IntPtr id, IntPtr data);
    [DllImport("comctl32.dll")] static extern IntPtr DefSubclassProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    static SubclassProc keepAlive; // evita che il garbage collector elimini il callback
    public static bool KeepActiveLook(IntPtr hwnd) {
        keepAlive = (h, msg, w, l, id, d) => {
            if (msg == 0x0086) return DefSubclassProc(h, msg, (IntPtr)1, l); // WM_NCACTIVATE
            return DefSubclassProc(h, msg, w, l);
        };
        bool ok = SetWindowSubclass(hwnd, keepAlive, (IntPtr)1, IntPtr.Zero);
        SendMessage(hwnd, 0x0086, (IntPtr)1, IntPtr.Zero);
        return ok;
    }
}
"@
}

$script:GlassLog = Join-Path $script:SettingsDir 'glass.log'
function Write-GlassLog([string]$Text) {
    try {
        if (-not (Test-Path $script:SettingsDir)) { New-Item -ItemType Directory $script:SettingsDir | Out-Null }
        Add-Content $script:GlassLog ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $Text)
    } catch { }
}

if ($script:UseAcrylic) {
    $chrome = New-Object System.Windows.Shell.WindowChrome
    $chrome.CaptionHeight = 0
    $chrome.GlassFrameThickness = New-Object System.Windows.Thickness(-1)
    $chrome.ResizeBorderThickness = New-Object System.Windows.Thickness(0)
    $chrome.CornerRadius = New-Object System.Windows.CornerRadius(0)
    $chrome.UseAeroCaptionButtons = $false
    [System.Windows.Shell.WindowChrome]::SetWindowChrome($window, $chrome)

    $window.add_SourceInitialized({
        try {
            $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
            [System.Windows.Interop.HwndSource]::FromHwnd($hwnd).CompositionTarget.BackgroundColor = [System.Windows.Media.Colors]::Transparent
            $r1 = [GlassDwm]::Set($hwnd, 20, 1)   # DWMWA_USE_IMMERSIVE_DARK_MODE
            $r2 = [GlassDwm]::Set($hwnd, 33, 2)   # DWMWA_WINDOW_CORNER_PREFERENCE = ROUND
            $r3 = [GlassDwm]::Set($hwnd, 38, 3)   # DWMWA_SYSTEMBACKDROP_TYPE = Acrylic
            $r4 = [GlassDwm]::KeepActiveLook($hwnd)
            Write-GlassLog ("acrylic build={0} dark=0x{1:X} corner=0x{2:X} backdrop=0x{3:X} sempreAttivo={4}" -f $script:OsBuild, $r1, $r2, $r3, $r4)
        } catch { Write-GlassLog "errore: $_" }
    })
} else {
    Write-GlassLog "fallback senza sfocatura (build $script:OsBuild)"
}
$GlyphPlay  = [string][char]0xE768
$GlyphPause = [string][char]0xE769
$Green = [System.Windows.Media.Color]::FromRgb(0x1D, 0xB9, 0x54)
$script:GreenBrush = New-Object System.Windows.Media.SolidColorBrush($Green)
$script:ErrorBrush = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromRgb(0xFF, 0x7A, 0x7A))
$script:MutedBrush = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromRgb(0xB3, 0xB3, 0xB3))
$GlyphHeart     = [string][char]0xE006
$GlyphHeartFill = [string][char]0xEB52
$GlyphRepeat    = [string][char]0xE8EE
$GlyphRepeatOne = [string][char]0xE8ED

# --- Stato ------------------------------------------------------------------
$script:Session  = $null
$script:LastKey  = $null
$script:CoverRetryUntil = [DateTime]::MinValue
$script:WebAfter = [DateTime]::MinValue
$script:HasSmtcCover = $false
$script:WebTried = $false
$script:BasePos  = [TimeSpan]::Zero
$script:BaseTime = [DateTime]::Now
$script:Dur      = [TimeSpan]::Zero
$script:Playing  = $false
$script:Hovering = $false
$script:ArtistName = ''
$script:Shuffle  = $false
$script:Repeat   = 'None'
$script:ModeHoldUntil = [DateTime]::MinValue
$script:Track    = $null   # brano corrente lato Web API: Key, Title, Id, Uri, Liked...

function Set-CardColor($Color) {
    $dark = [System.Windows.Media.Color]::FromArgb([byte]$script:TintA, [byte]($Color.R * 0.45), [byte]($Color.G * 0.45), [byte]($Color.B * 0.45))
    $end  = [System.Windows.Media.Color]::FromArgb([byte]$script:TintB, 0x10, 0x10, 0x10)
    $brush = New-Object System.Windows.Media.LinearGradientBrush($dark, $end, (New-Object System.Windows.Point(0, 0)), (New-Object System.Windows.Point(1, 1)))
    $script:ui.Card.Background = $brush
}

function Set-Idle {
    $script:Session = $null
    $script:LastKey = $null
    $script:Playing = $false
    $script:Dur = [TimeSpan]::Zero
    $script:Track = $null
    $script:ui.TitleText.Text = 'Spotify'
    $script:ArtistName = 'Non in riproduzione - clicca la copertina per aprirlo'
    $script:ui.ArtistText.Text = $script:ArtistName
    Update-LikeUi
    Set-ModeUi $false 'None'
    $script:ui.Cover.Background = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromRgb(0x28, 0x28, 0x28))
    $script:ui.CoverIcon.Visibility = 'Visible'
    $script:ui.PlayBtn.Content = $GlyphPlay
    Set-TrayText 'Spotify Widget'
    $script:ui.Card.Background = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromArgb([byte]$script:IdleA, 0x18, 0x18, 0x18))
}

function Set-CoverImage($Bmp) {
    $brush = New-Object System.Windows.Media.ImageBrush($Bmp)
    $brush.Stretch = 'UniformToFill'
    $script:ui.Cover.Background = $brush
    $script:ui.CoverIcon.Visibility = 'Collapsed'
    try { Set-CardColor (Get-AverageColor $Bmp) } catch { }
}

function Set-CoverPlaceholder {
    $script:ui.Cover.Background = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromRgb(0x28, 0x28, 0x28))
    $script:ui.CoverIcon.Visibility = 'Visible'
}

# --- Copertina di riserva dal web ---------------------------------------------
# Spotify a volte non passa la copertina a Windows: la cerco sui cataloghi
# pubblici di iTunes e Deezer (nessun account richiesto), senza bloccare la UI.
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$script:Http = New-Object System.Net.Http.HttpClient
$script:Http.Timeout = [TimeSpan]::FromSeconds(8)
$script:CoverCache = @{}
$script:Web = $null

function New-BitmapFromBytes([byte[]]$Bytes) {
    $ms = New-Object System.IO.MemoryStream(, $Bytes)
    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bmp.StreamSource = $ms
    $bmp.EndInit()
    $bmp.Freeze()
    return $bmp
}

function Start-NextWebSource {
    $w = $script:Web
    if ($w.Sources.Count -eq 0) { $script:Web = $null; return }
    $src = $w.Sources[0]; $w.Sources.RemoveAt(0)
    $w.Kind = $src.Kind
    $w.Stage = 'json'
    $w.Task = $script:Http.GetStringAsync($src.Url)
}

function Start-WebCover($Props) {
    $key = "$($Props.Artist)|$($Props.AlbumTitle)|$(if (-not $Props.AlbumTitle) { $Props.Title })"
    if ($script:CoverCache.ContainsKey($key)) { Set-CoverImage $script:CoverCache[$key]; return }
    $q = [uri]::EscapeDataString($(if ($Props.AlbumTitle) { "$($Props.Artist) $($Props.AlbumTitle)" } else { "$($Props.Artist) $($Props.Title)" }))
    $sources = New-Object System.Collections.ArrayList
    [void]$sources.Add(@{ Kind = 'itunes'; Url = "https://itunes.apple.com/search?media=music&entity=album&limit=1&term=$q" })
    [void]$sources.Add(@{ Kind = 'deezer'; Url = "https://api.deezer.com/search/album?limit=1&q=$q" })
    $script:Web = @{ Key = $key; TrackKey = $script:LastKey; Sources = $sources; Stage = $null; Kind = $null; Task = $null }
    Start-NextWebSource
}

function Step-WebCover {
    $w = $script:Web
    if (-not $w -or -not $w.Task -or -not $w.Task.IsCompleted) { return }
    if ($w.TrackKey -ne $script:LastKey) { $script:Web = $null; return }
    if ($w.Task.Status -ne 'RanToCompletion') { Start-NextWebSource; return }
    if ($w.Stage -eq 'json') {
        $img = $null
        try {
            $j = $w.Task.Result | ConvertFrom-Json
            if ($w.Kind -eq 'itunes' -and $j.resultCount -gt 0) { $img = $j.results[0].artworkUrl100 -replace '100x100bb', '600x600bb' }
            if ($w.Kind -eq 'deezer' -and $j.data) { $img = $j.data[0].cover_xl }
        } catch { }
        if ($img) { $w.Stage = 'img'; $w.Task = $script:Http.GetByteArrayAsync($img) } else { Start-NextWebSource }
    } else {
        try {
            $bmp = New-BitmapFromBytes $w.Task.Result
            $script:CoverCache[$w.Key] = $bmp
            Set-CoverImage $bmp
            $script:Web = $null
        } catch { Start-NextWebSource }
    }
}

function Update-Cover($Props) {
    # 1) copertina fornita da Spotify (preferita)
    if ([DateTime]::Now -lt $script:CoverRetryUntil -or -not $script:HasSmtcCover) {
        $bmp = Get-Cover $Props
        if ($bmp) { Set-CoverImage $bmp; $script:HasSmtcCover = $true; $script:Web = $null; return }
    }
    # 2) nessuna copertina da Spotify dopo un attimo: cerco online (una volta per brano)
    if (-not $script:HasSmtcCover -and -not $script:WebTried -and [DateTime]::Now -gt $script:WebAfter) {
        $script:WebTried = $true
        Start-WebCover $Props
    }
    Step-WebCover
}

# --- Casuale / ripeti (via Windows, nessun login) ------------------------------
function Set-ActiveBtn($Btn, [bool]$On) {
    if ($On) { $Btn.Foreground = $script:GreenBrush }
    else { $Btn.ClearValue([System.Windows.Controls.Control]::ForegroundProperty) }
}

function Set-ModeUi([bool]$ShuffleOn, [string]$RepeatMode) {
    $script:Shuffle = $ShuffleOn
    $script:Repeat = $RepeatMode
    Set-ActiveBtn $script:ui.ShuffleBtn $ShuffleOn
    $script:ui.ShuffleBtn.ToolTip = if ($ShuffleOn) { 'Riproduzione casuale: attiva' } else { 'Riproduzione casuale: disattivata' }
    $script:ui.RepeatBtn.Content = if ($RepeatMode -eq 'Track') { $GlyphRepeatOne } else { $GlyphRepeat }
    Set-ActiveBtn $script:ui.RepeatBtn ($RepeatMode -ne 'None')
    $script:ui.RepeatBtn.ToolTip = switch ($RepeatMode) {
        'List'  { 'Ripeti la playlist' }
        'Track' { 'Ripeti solo questo brano' }
        default { 'Ripeti: disattivato' }
    }
}

# --- Messaggio temporaneo al posto dell'artista --------------------------------
$script:FlashTimer = $null
function Show-Flash([string]$Text, [bool]$IsError = $false) {
    $script:ui.ArtistText.Text = $Text
    $script:ui.ArtistText.Foreground = if ($IsError) { $script:ErrorBrush } else { $script:GreenBrush }
    if (-not $script:FlashTimer) {
        $script:FlashTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:FlashTimer.Interval = [TimeSpan]::FromSeconds(2.8)
        $script:FlashTimer.add_Tick({
            $script:FlashTimer.Stop()
            $script:ui.ArtistText.Text = $script:ArtistName
            $script:ui.ArtistText.Foreground = $script:MutedBrush
        })
    }
    $script:FlashTimer.Stop(); $script:FlashTimer.Start()
}

# --- Account Spotify (Web API) ---------------------------------------------------
# Login "Authorization Code + PKCE": nessuna password o client secret nel widget.
# Il Client ID dell'app sviluppatore sta in spotify-app.json accanto allo script
# (viaggia con la cartella); i token stanno cifrati con DPAPI nel profilo utente.
Add-Type -AssemblyName System.Security
$script:AppConfigFile = Join-Path $PSScriptRoot 'spotify-app.json'
$script:AuthFile      = Join-Path $script:SettingsDir 'auth.dat'
$script:RedirectPort  = 43821
$script:RedirectUri   = "http://127.0.0.1:$($script:RedirectPort)/callback"
$script:Scopes = 'user-read-currently-playing user-read-playback-state user-library-read user-library-modify ' +
                 'playlist-read-private playlist-read-collaborative playlist-modify-private playlist-modify-public'
$script:ClientId = $null
$script:Auth     = $null
$script:Pending  = New-Object System.Collections.ArrayList
$script:Playlists = $null
$script:PlaylistsAt = [DateTime]::MinValue
$script:PlaylistsLoading = $false
$Api = 'https://api.spotify.com/v1'

if (Test-Path $script:AppConfigFile) {
    try { $script:ClientId = (Get-Content $script:AppConfigFile -Raw | ConvertFrom-Json).clientId } catch { }
}

function Save-Auth {
    try {
        if (-not $script:Auth) { if (Test-Path $script:AuthFile) { Remove-Item $script:AuthFile -Force }; return }
        if (-not (Test-Path $script:SettingsDir)) { New-Item -ItemType Directory $script:SettingsDir | Out-Null }
        $json = [pscustomobject]@{
            access = $script:Auth.access; refresh = $script:Auth.refresh; expires = $script:Auth.expires.ToString('o')
            userId = $script:Auth.userId; userName = $script:Auth.userName; clientId = $script:ClientId
        } | ConvertTo-Json -Compress
        $enc = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($json), $null,
                                                              [Security.Cryptography.DataProtectionScope]::CurrentUser)
        [IO.File]::WriteAllBytes($script:AuthFile, $enc)
    } catch { }
}

function Read-Auth {
    $script:Auth = $null
    if (-not (Test-Path $script:AuthFile)) { return }
    try {
        $dec = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($script:AuthFile), $null,
                                                               [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $o = [Text.Encoding]::UTF8.GetString($dec) | ConvertFrom-Json
        if ($o.clientId -ne $script:ClientId -or -not $o.refresh) { return }
        $script:Auth = @{
            access = $o.access; refresh = $o.refresh
            expires = [DateTime]::Parse($o.expires, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            userId = $o.userId; userName = $o.userName
        }
    } catch { $script:Auth = $null }
}

function Request-Token([hashtable]$Form) {
    $d = New-Object 'System.Collections.Generic.Dictionary[string,string]'
    foreach ($k in $Form.Keys) { $d[$k] = [string]$Form[$k] }
    $t = $script:Http.PostAsync('https://accounts.spotify.com/api/token', (New-Object System.Net.Http.FormUrlEncodedContent($d)))
    if (-not $t.Wait(10000)) { throw 'timeout' }
    $text = $t.Result.Content.ReadAsStringAsync().Result
    if (-not $t.Result.IsSuccessStatusCode) { throw "token $([int]$t.Result.StatusCode): $text" }
    return $text | ConvertFrom-Json
}

function Set-AuthToken($Tok) {
    if (-not $script:Auth) { $script:Auth = @{} }
    $script:Auth.access = $Tok.access_token
    if ($Tok.refresh_token) { $script:Auth.refresh = $Tok.refresh_token }   # Spotify puo' ruotarlo
    $script:Auth.expires = [DateTime]::UtcNow.AddSeconds([int]$Tok.expires_in)
}

function Confirm-Token {
    if (-not $script:Auth -or -not $script:Auth.refresh) { return $false }
    if ($script:Auth.access -and $script:Auth.expires -gt [DateTime]::UtcNow.AddSeconds(60)) { return $true }
    try {
        Set-AuthToken (Request-Token @{ grant_type = 'refresh_token'; refresh_token = $script:Auth.refresh; client_id = $script:ClientId })
        Save-Auth
        return $true
    } catch {
        if ("$_" -match 'invalid_grant|invalid_client') { $script:Auth = $null; Save-Auth; Update-AccountUi; Update-LikeUi }
        return $false
    }
}

function Invoke-ApiSync([string]$Url) {
    if (-not (Confirm-Token)) { throw 'non collegato' }
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
    $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $script:Auth.access)
    $t = $script:Http.SendAsync($req)
    if (-not $t.Wait(10000)) { throw 'timeout' }
    $text = $t.Result.Content.ReadAsStringAsync().Result
    if (-not $t.Result.IsSuccessStatusCode) { throw "$([int]$t.Result.StatusCode) $text" }
    if ($text) { return $text | ConvertFrom-Json }
}

# Richiesta asincrona: il risultato arriva a $Then (param $r, $State) senza bloccare il widget.
function Send-Api([string]$Method, [string]$Url, $Body, [scriptblock]$Then, $State, [int]$Attempt = 0) {
    if (-not (Confirm-Token)) {
        if ($Then) { & $Then @{ Ok = $false; Status = 0; Data = $null; Text = 'non collegato' } $State }
        return
    }
    $req = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod($Method)), $Url)
    $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $script:Auth.access)
    if ($null -ne $Body) {
        $req.Content = New-Object System.Net.Http.StringContent(($Body | ConvertTo-Json -Compress -Depth 5), [Text.Encoding]::UTF8, 'application/json')
    }
    [void]$script:Pending.Add(@{ Task = $script:Http.SendAsync($req); Method = $Method; Url = $Url; Body = $Body
                                 Then = $Then; State = $State; Attempt = $Attempt })
}

function Step-Pending {
    for ($i = $script:Pending.Count - 1; $i -ge 0; $i--) {
        $p = $script:Pending[$i]
        if (-not $p.Task.IsCompleted) { continue }
        $script:Pending.RemoveAt($i)
        $r = @{ Ok = $false; Status = 0; Data = $null; Text = 'errore di rete' }
        if ($p.Task.Status -eq 'RanToCompletion') {
            $resp = $p.Task.Result
            $r.Status = [int]$resp.StatusCode
            $r.Ok = $resp.IsSuccessStatusCode
            try { $r.Text = $resp.Content.ReadAsStringAsync().Result } catch { $r.Text = '' }
            if ($r.Text) { try { $r.Data = $r.Text | ConvertFrom-Json } catch { } }
            if ($r.Status -eq 401 -and $p.Attempt -eq 0 -and $script:Auth) {
                $script:Auth.expires = [DateTime]::MinValue   # token scaduto: rinnovo e riprovo una volta
                Send-Api $p.Method $p.Url $p.Body $p.Then $p.State 1
                continue
            }
        }
        if ($p.Then) { try { & $p.Then $r $p.State } catch { } }
    }
}

# Spotify sta migrando alcuni endpoint (/me/library, /playlists/{id}/items):
# provo la variante nuova e, se non esiste per questa app, quella classica.
function Send-ApiChain([array]$Variants, [scriptblock]$Then, $State) {
    $v = $Variants[0]
    Send-Api $v.Method $v.Url $v.Body {
        param($r, $st)
        if (-not $r.Ok -and $r.Status -in 400, 403, 404, 405, 410 -and $st.Rest.Count -gt 0) {
            Send-ApiChain $st.Rest $st.Then $st.State
            return
        }
        if ($st.Then) { & $st.Then $r $st.State }
    } @{ Rest = @($Variants | Select-Object -Skip 1); Then = $Then; State = $State }
}

# --- Brano corrente: ID Spotify e stato "Mi piace" --------------------------------
function Update-LikeUi {
    $t = $script:Track
    $like = $script:ui.LikeBtn; $add = $script:ui.AddBtn
    if ($t -and $t.Liked) {
        $like.Content = $GlyphHeartFill; $like.Foreground = $script:GreenBrush
        $like.ToolTip = 'Rimuovi dai brani che ti piacciono'
    } else {
        $like.Content = $GlyphHeart; $like.ClearValue([System.Windows.Controls.Control]::ForegroundProperty)
        $like.ToolTip = if ($script:Auth) { 'Aggiungi ai brani che ti piacciono' } else { 'Mi piace (collega prima il tuo account Spotify)' }
    }
    $add.ToolTip = if ($script:Auth) { 'Aggiungi a playlist' } else { 'Aggiungi a playlist (collega prima il tuo account Spotify)' }
    $ready = (-not $script:Auth) -or ($t -and $t.Id)
    $like.Opacity = if ($ready) { 1.0 } else { 0.35 }
    $add.Opacity  = if ($ready) { 1.0 } else { 0.35 }
}

function Step-TrackLookup {
    if (-not $script:Auth) { return }
    $t = $script:Track
    if (-not $t -or $t.Busy) { return }
    if (-not $t.Id) {
        if ($t.Tries -ge 5 -or [DateTime]::Now -lt $t.NextAt) { return }
        $t.Busy = $true; $t.Tries++
        Send-Api 'GET' "$Api/me/player/currently-playing" $null {
            param($r, $st)
            $st.Busy = $false
            if (-not [object]::ReferenceEquals($st, $script:Track)) { return }
            $item = if ($r.Ok -and $r.Data) { $r.Data.item } else { $null }
            if ($item -and $item.id -and $item.name -eq $st.Title) {
                $st.Id = $item.id; $st.Uri = $item.uri; $st.LikeAt = [DateTime]::MinValue
                Update-LikeUi
            } else {
                $st.NextAt = [DateTime]::Now.AddSeconds(2)   # Spotify non ha ancora aggiornato: riprovo
            }
        } $t
        return
    }
    if ([DateTime]::Now -ge $t.LikeAt) {
        # stato "Mi piace" ricontrollato ogni 30 s (puo' cambiare anche dall'app)
        $t.Busy = $true; $t.LikeAt = [DateTime]::Now.AddSeconds(30)
        $u = [uri]::EscapeDataString($t.Uri)
        Send-ApiChain @(
            @{ Method = 'GET'; Url = "$Api/me/library/contains?uris=$u" },
            @{ Method = 'GET'; Url = "$Api/me/tracks/contains?ids=$($t.Id)" }
        ) {
            param($r, $st)
            $st.Busy = $false
            if ($r.Ok -and [object]::ReferenceEquals($st, $script:Track)) { $st.Liked = [bool](@($r.Data)[0]); Update-LikeUi }
        } $t
    }
}

function Switch-Like {
    if (-not $script:Auth) { Show-AuthWindow; return }
    $t = $script:Track
    if (-not $t -or -not $t.Id) { Show-Flash 'Brano non ancora riconosciuto su Spotify' $true; return }
    $want = -not $t.Liked
    $t.Liked = $want; Update-LikeUi
    $t.LikeAt = [DateTime]::Now.AddSeconds(30)
    $m = if ($want) { 'PUT' } else { 'DELETE' }
    $u = [uri]::EscapeDataString($t.Uri)
    Send-ApiChain @(
        @{ Method = $m; Url = "$Api/me/library?uris=$u" },
        @{ Method = $m; Url = "$Api/me/tracks?ids=$($t.Id)" }
    ) {
        param($r, $st)
        if ($r.Ok) {
            Show-Flash $(if ($st.Want) { 'Aggiunto ai brani che ti piacciono' } else { 'Rimosso dai brani che ti piacciono' })
        } else {
            $st.T.Liked = -not $st.Want; Update-LikeUi
            Show-Flash "Mi piace non salvato (errore $($r.Status))" $true
        }
    } @{ T = $t; Want = $want }
}

# --- Playlist -----------------------------------------------------------------------
function Show-PlaylistMessage([string]$Text) {
    $script:ui.PlaylistList.Children.Clear()
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text; $tb.Foreground = $script:MutedBrush; $tb.FontSize = 12.5
    $tb.TextWrapping = 'Wrap'; $tb.Margin = New-Object System.Windows.Thickness(10, 6, 10, 8)
    [void]$script:ui.PlaylistList.Children.Add($tb)
}

function Update-PlaylistList {
    if (-not $script:Playlists -or $script:Playlists.Count -eq 0) {
        Show-PlaylistMessage 'Non hai playlist tue o collaborative a cui aggiungere brani.'
        return
    }
    $script:ui.PlaylistList.Children.Clear()
    foreach ($pl in $script:Playlists) {
        $b = New-Object System.Windows.Controls.Button
        $b.Style = $window.FindResource('ListBtn')
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $pl.Name; $tb.TextTrimming = 'CharacterEllipsis'
        $b.Content = $tb; $b.Tag = $pl
        $b.add_Click({ param($sender, $e) Add-ToPlaylist $sender.Tag })
        [void]$script:ui.PlaylistList.Children.Add($b)
    }
}

$script:OnPlaylistPage = {
    param($r, $st)
    if (-not $r.Ok) {
        $script:PlaylistsLoading = $false
        Show-PlaylistMessage "Playlist non caricate (errore $($r.Status)). Riprova tra poco."
        return
    }
    foreach ($p in @($r.Data.items)) {
        if ($p -and ($p.owner.id -eq $script:Auth.userId -or $p.collaborative)) { [void]$st.Acc.Add(@{ Id = $p.id; Name = $p.name }) }
    }
    if ($r.Data.next -and $st.Pages -lt 10) {
        $st.Pages++
        Send-Api 'GET' $r.Data.next $null $script:OnPlaylistPage $st
    } else {
        $script:Playlists = $st.Acc
        $script:PlaylistsAt = [DateTime]::Now
        $script:PlaylistsLoading = $false
        Update-PlaylistList
    }
}

function Get-UserPlaylists {
    if ($script:PlaylistsLoading) { return }
    $script:PlaylistsLoading = $true
    Send-Api 'GET' "$Api/me/playlists?limit=50" $null $script:OnPlaylistPage @{ Acc = (New-Object System.Collections.ArrayList); Pages = 1 }
}

function Open-PlaylistPicker {
    if (-not $script:Auth) { Show-AuthWindow; return }
    if (-not $script:Track -or -not $script:Track.Id) { Show-Flash 'Brano non ancora riconosciuto su Spotify' $true; return }
    if ($script:Playlists) { Update-PlaylistList } else { Show-PlaylistMessage 'Caricamento delle tue playlist...' }
    $script:ui.PlaylistPopup.IsOpen = $true
    if (-not $script:Playlists -or ([DateTime]::Now - $script:PlaylistsAt).TotalSeconds -gt 60) { Get-UserPlaylists }
}

function Add-ToPlaylist($Pl) {
    $script:ui.PlaylistPopup.IsOpen = $false
    $t = $script:Track
    if (-not $t -or -not $t.Uri) { Show-Flash 'Brano non ancora riconosciuto su Spotify' $true; return }
    $body = @{ uris = @($t.Uri) }
    Send-ApiChain @(
        @{ Method = 'POST'; Url = "$Api/playlists/$($Pl.Id)/items"; Body = $body },
        @{ Method = 'POST'; Url = "$Api/playlists/$($Pl.Id)/tracks"; Body = $body }
    ) {
        param($r, $st)
        if ($r.Ok) { Show-Flash "Aggiunto a $($st.Name)" }
        else { Show-Flash "Non aggiunto a $($st.Name) (errore $($r.Status))" $true }
    } $Pl
}

# --- Collegamento account (finestra guidata) ---------------------------------------
function New-RandomString([int]$Length) {
    $chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
    $bytes = New-Object byte[] $Length
    (New-Object System.Security.Cryptography.RNGCryptoServiceProvider).GetBytes($bytes)
    -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

function ConvertTo-Base64Url([byte[]]$Bytes) {
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

$script:AuthWin = $null
$script:Login = $null
$script:AuthXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Collega Spotify" Width="470" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen" Background="#FF1C1C1C" FontFamily="Segoe UI" FontSize="13"
        Topmost="True" ShowInTaskbar="True">
  <Window.Resources>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="#FF2F2F2F"/>
      <Setter Property="Padding" Value="16,7"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="16" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#FF1DB954"/>
      <Setter Property="Foreground" Value="Black"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#FF2A2A2A"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="BorderBrush" Value="#FF3D3D3D"/>
      <Setter Property="CaretBrush" Value="White"/>
      <Setter Property="Padding" Value="7,6"/>
      <Setter Property="FontFamily" Value="Consolas"/>
    </Style>
    <Style x:Key="Step" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#FFE6E6E6"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,14,0,6"/>
      <Setter Property="LineHeight" Value="19"/>
    </Style>
  </Window.Resources>
  <StackPanel Margin="26,20,26,24">
    <TextBlock Text="Collega il tuo account Spotify" FontSize="19" FontWeight="SemiBold" Foreground="White"/>
    <TextBlock TextWrapping="Wrap" Foreground="#FFA8A8A8" Margin="0,6,0,0" LineHeight="19"
               Text="Serve per mettere Mi piace e aggiungere brani alle playlist dal widget. Su ogni PC lo fai una volta sola: i dati di accesso restano cifrati nel tuo profilo Windows."/>

    <StackPanel x:Name="SetupPanel">
      <TextBlock Style="{StaticResource Step}" Text="1. Apri la dashboard sviluppatori di Spotify e crea un'app (nome e descrizione a piacere)."/>
      <Button x:Name="DashBtn" Style="{StaticResource Btn}" Content="Apri la dashboard" HorizontalAlignment="Left"/>

      <TextBlock Style="{StaticResource Step}" Text="2. Nel campo Redirect URIs aggiungi questo indirizzo, poi spunta Web API e salva."/>
      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBox x:Name="RedirectBox" IsReadOnly="True"/>
        <Button x:Name="CopyBtn" Grid.Column="1" Style="{StaticResource Btn}" Content="Copia" Margin="8,0,0,0"/>
      </Grid>

      <TextBlock Style="{StaticResource Step}" Text="3. Copia il Client ID dalla pagina dell'app e incollalo qui."/>
      <TextBox x:Name="ClientIdBox"/>

      <Button x:Name="ConnectBtn" Style="{StaticResource Primary}" Content="Collega account" HorizontalAlignment="Left" Margin="0,18,0,0"/>
    </StackPanel>

    <StackPanel x:Name="ConnectedPanel" Visibility="Collapsed" Margin="0,16,0,0">
      <TextBlock x:Name="ConnectedText" Foreground="White" FontSize="14" TextWrapping="Wrap"/>
      <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
        <Button x:Name="CloseAuthBtn" Style="{StaticResource Primary}" Content="Fatto"/>
        <Button x:Name="LogoutBtn" Style="{StaticResource Btn}" Content="Scollega account" Margin="10,0,0,0"/>
      </StackPanel>
    </StackPanel>

    <TextBlock x:Name="StatusText" TextWrapping="Wrap" Margin="0,14,0,0" Foreground="#FFA8A8A8" LineHeight="19"/>
  </StackPanel>
</Window>
'@

function Set-AuthStatus([string]$Text, [bool]$IsError = $false) {
    if (-not $script:AuthWin) { return }
    $st = $script:AuthWin.FindName('StatusText')
    $st.Text = $Text
    $st.Foreground = if ($IsError) { $script:ErrorBrush } else { $script:MutedBrush }
}

function Update-AccountUi {
    $label = if ($script:Auth) { "Account Spotify ($($script:Auth.userName))..." } else { 'Collega account Spotify...' }
    if ($script:MiAccount) { $script:MiAccount.Header = $label }
    if ($script:TrayAccount) { $script:TrayAccount.Text = $label }
    $w = $script:AuthWin
    if (-not $w) { return }
    if ($script:Auth) {
        $w.FindName('SetupPanel').Visibility = 'Collapsed'
        $w.FindName('ConnectedPanel').Visibility = 'Visible'
        $w.FindName('ConnectedText').Text = "Collegato come $($script:Auth.userName). Ora puoi usare il cuore e il + nel widget."
    } else {
        $w.FindName('SetupPanel').Visibility = 'Visible'
        $w.FindName('ConnectedPanel').Visibility = 'Collapsed'
    }
}

function Stop-Login {
    if ($script:Login) {
        try { $script:Login.Timer.Stop() } catch { }
        try { $script:Login.Listener.Stop() } catch { }
        $script:Login = $null
    }
    if ($script:AuthWin) { $script:AuthWin.FindName('ConnectBtn').IsEnabled = $true }
}

function Send-LoginPage($Client, [string]$Title, [string]$Message) {
    $html = "<!doctype html><html lang='it'><head><meta charset='utf-8'><title>$Title</title></head>" +
            "<body style='margin:0;height:100vh;display:grid;place-items:center;background:#121212;color:#fff;font-family:Segoe UI,sans-serif'>" +
            "<div style='text-align:center'><h1 style='font-weight:600;font-size:24px'>$Title</h1><p style='color:#b3b3b3'>$Message</p></div></body></html>"
    $body = [Text.Encoding]::UTF8.GetBytes($html)
    $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
    $ns = $Client.GetStream()
    $ns.Write($head, 0, $head.Length); $ns.Write($body, 0, $body.Length); $ns.Flush()
    $Client.Close()
}

function Complete-Login([string]$Code) {
    try {
        Set-AuthStatus 'Accesso ricevuto, completo il collegamento...'
        $tok = Request-Token @{ grant_type = 'authorization_code'; code = $Code; redirect_uri = $script:RedirectUri
                               client_id = $script:ClientId; code_verifier = $script:Login.Verifier }
        $script:Auth = @{}
        Set-AuthToken $tok
        $me = Invoke-ApiSync "$Api/me"
        $script:Auth.userId = $me.id
        $script:Auth.userName = if ($me.display_name) { $me.display_name } else { $me.id }
        Save-Auth
        $script:Playlists = $null
        if ($script:Track) { $script:Track.Tries = 0; $script:Track.NextAt = [DateTime]::Now }
        Update-AccountUi; Update-LikeUi
        Set-AuthStatus ''
    } catch {
        $script:Auth = $null
        $msg = "$_"
        if ($msg -match '403') { $msg = 'Spotify ha rifiutato l''accesso (403). Controlla che l''app sia tua e che Web API sia selezionata.' }
        Set-AuthStatus "Collegamento non riuscito: $msg" $true
    }
}

function Step-Login {
    $l = $script:Login
    if (-not $l) { return }
    if ([DateTime]::Now -gt $l.Until) { Stop-Login; Set-AuthStatus 'Tempo scaduto: premi di nuovo Collega account.' $true; return }
    if (-not $l.Listener.Pending()) { return }
    $client = $l.Listener.AcceptTcpClient()
    try {
        $client.ReceiveTimeout = 1500
        $reader = New-Object System.IO.StreamReader($client.GetStream(), [Text.Encoding]::ASCII)
        $line = $reader.ReadLine()
        $path = ($line -split ' ')[1]
        if (-not $path -or -not $path.StartsWith('/callback')) {
            $client.Close(); return   # es. favicon: ignoro e continuo ad aspettare
        }
        $q = @{}
        $qs = if ($path.Contains('?')) { $path.Substring($path.IndexOf('?') + 1) } else { '' }
        foreach ($pair in $qs -split '&') {
            if (-not $pair) { continue }
            $kv = $pair -split '=', 2
            $q[[uri]::UnescapeDataString($kv[0])] = if ($kv.Count -gt 1) { [uri]::UnescapeDataString($kv[1].Replace('+', ' ')) } else { '' }
        }
        if ($q.error) {
            Send-LoginPage $client 'Collegamento annullato' 'Puoi chiudere questa scheda e riprovare dal widget.'
            Stop-Login
            Set-AuthStatus $(if ($q.error -eq 'access_denied') { 'Hai annullato l''accesso su Spotify.' } else { "Spotify ha risposto: $($q.error)" }) $true
            return
        }
        if ($q.state -ne $l.State -or -not $q.code) {
            Send-LoginPage $client 'Richiesta non valida' 'Torna al widget e premi di nuovo Collega account.'
            Stop-Login; Set-AuthStatus 'Risposta di Spotify non valida: riprova.' $true
            return
        }
        Send-LoginPage $client 'Widget collegato a Spotify' 'Puoi chiudere questa scheda e tornare al widget.'
        $code = $q.code
        $script:Login.Timer.Stop(); try { $script:Login.Listener.Stop() } catch { }
        Complete-Login $code
        $script:Login = $null
        if ($script:AuthWin) { $script:AuthWin.FindName('ConnectBtn').IsEnabled = $true }
    } catch {
        try { $client.Close() } catch { }
    }
}

function Start-Login {
    $w = $script:AuthWin
    $cid = $w.FindName('ClientIdBox').Text.Trim()
    if ($cid -notmatch '^[0-9a-fA-F]{32}$') {
        Set-AuthStatus 'Il Client ID e'' un codice di 32 caratteri (lettere a-f e numeri): copialo dalla pagina dell''app.' $true
        return
    }
    Stop-Login
    $script:ClientId = $cid.ToLower()
    try { [pscustomobject]@{ clientId = $script:ClientId } | ConvertTo-Json | Set-Content $script:AppConfigFile -Encoding UTF8 } catch { }

    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $script:RedirectPort)
        $listener.Start()
    } catch {
        Set-AuthStatus "La porta $($script:RedirectPort) e' occupata da un altro programma: chiudilo e riprova." $true
        return
    }
    $verifier = New-RandomString 64
    $challenge = ConvertTo-Base64Url ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier)))
    $state = New-RandomString 16
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $timer.add_Tick({ try { Step-Login } catch { } })
    $script:Login = @{ Listener = $listener; Verifier = $verifier; State = $state; Timer = $timer; Until = [DateTime]::Now.AddMinutes(5) }
    $timer.Start()

    $url = 'https://accounts.spotify.com/authorize?response_type=code' +
           "&client_id=$($script:ClientId)" +
           "&redirect_uri=$([uri]::EscapeDataString($script:RedirectUri))" +
           "&scope=$([uri]::EscapeDataString($script:Scopes))" +
           "&code_challenge_method=S256&code_challenge=$challenge&state=$state"
    Start-Process $url
    $w.FindName('ConnectBtn').IsEnabled = $false
    Set-AuthStatus 'Si e'' aperto il browser: accedi a Spotify e premi Accetta. Poi torna qui.'
}

function Show-AuthWindow {
    if ($script:AuthWin) { $script:AuthWin.Activate() | Out-Null; return }
    $w = [Windows.Markup.XamlReader]::Parse($script:AuthXaml)
    $script:AuthWin = $w
    $w.FindName('RedirectBox').Text = $script:RedirectUri
    $w.FindName('ClientIdBox').Text = if ($script:ClientId) { $script:ClientId } else { '' }
    $w.FindName('DashBtn').add_Click({ Start-Process 'https://developer.spotify.com/dashboard' })
    $w.FindName('CopyBtn').add_Click({
        [System.Windows.Clipboard]::SetText($script:RedirectUri)
        Set-AuthStatus 'Indirizzo copiato.'
    })
    $w.FindName('ConnectBtn').add_Click({ Start-Login })
    $w.FindName('CloseAuthBtn').add_Click({ $script:AuthWin.Close() })
    $w.FindName('LogoutBtn').add_Click({
        $script:Auth = $null; Save-Auth
        $script:Playlists = $null
        if ($script:Track) { $script:Track.Liked = $false }
        Update-AccountUi; Update-LikeUi
        Set-AuthStatus 'Account scollegato da questo PC.'
    })
    $w.add_SourceInitialized({
        try { [void][GlassDwm]::Set((New-Object System.Windows.Interop.WindowInteropHelper($script:AuthWin)).Handle, 20, 1) } catch { }
    })
    $w.add_Closed({ Stop-Login; $script:AuthWin = $null })
    Update-AccountUi
    $w.Show()
    $w.Activate() | Out-Null
}

Read-Auth

# --- Modalita' diagnostica: verifica gli endpoint con l'account collegato -----------
if ($ApiTest) {
    if (-not $script:Auth) { 'Nessun account collegato.'; return }
    try { $me = Invoke-ApiSync "$Api/me"; "Utente: $($me.display_name) ($($me.id))" } catch { "me: $_" }
    try {
        $cp = Invoke-ApiSync "$Api/me/player/currently-playing"
        if ($cp.item) { "In riproduzione: $($cp.item.name) [$($cp.item.uri)]" } else { 'In riproduzione: niente' }
    } catch { "currently-playing: $_"; $cp = $null }
    if ($cp.item) {
        foreach ($u in "$Api/me/library/contains?uris=$([uri]::EscapeDataString($cp.item.uri))", "$Api/me/tracks/contains?ids=$($cp.item.id)") {
            try { "OK  $u -> $(Invoke-ApiSync $u | ConvertTo-Json -Compress)" } catch { "ERR $u -> $_" }
        }
    }
    try {
        $pl = Invoke-ApiSync "$Api/me/playlists?limit=50"
        $mine = @($pl.items | Where-Object { $_.owner.id -eq $me.id -or $_.collaborative })
        "Playlist totali (prima pagina): $(@($pl.items).Count), modificabili: $($mine.Count)"
    } catch { "playlists: $_" }
    return
}

function Update-Media {
    $s = Get-SpotifySession
    if (-not $s) { if ($script:LastKey -ne '__idle') { Set-Idle; $script:LastKey = '__idle' }; return }
    $script:Session = $s

    $props = Wait-WinRt ($s.TryGetMediaPropertiesAsync()) $PropsType 1500
    if ($props) {
        $key = "$($props.Title)|$($props.Artist)|$($props.AlbumTitle)"
        if ($key -ne $script:LastKey) {
            $script:LastKey = $key
            $script:ui.TitleText.Text = if ($props.Title) { $props.Title } else { 'Spotify' }
            $script:ArtistName = if ($props.Artist) { $props.Artist } else { '' }
            if (-not ($script:FlashTimer -and $script:FlashTimer.IsEnabled)) { $script:ui.ArtistText.Text = $script:ArtistName }
            # il brano per la Web API (Mi piace / playlist) va cercato di nuovo
            $script:Track = @{ Key = $key; Title = $props.Title; Id = $null; Uri = $null; Liked = $false
                               Tries = 0; NextAt = [DateTime]::Now.AddMilliseconds(800); Busy = $false; LikeAt = [DateTime]::MinValue }
            Update-LikeUi
            $script:ui.TitleText.ToolTip = $props.Title
            Set-TrayText ("$($props.Title) - $($props.Artist)")
            $script:ui.ArtistText.ToolTip = $props.Artist
            # Spotify a volte aggiorna la copertina un attimo dopo il titolo: riprovo per qualche secondo
            $script:CoverRetryUntil = [DateTime]::Now.AddSeconds(4)
            $script:WebAfter = [DateTime]::Now.AddSeconds(1.5)
            $script:HasSmtcCover = $false
            $script:WebTried = $false
            $script:Web = $null
            Set-CoverPlaceholder
        }
        Update-Cover $props
    }

    $pi = $s.GetPlaybackInfo()
    $script:Playing = ($pi.PlaybackStatus.ToString() -eq 'Playing')
    if ([DateTime]::Now -gt $script:ModeHoldUntil) {
        $rep = if ($null -ne $pi.AutoRepeatMode) { $pi.AutoRepeatMode.ToString() } else { 'None' }
        Set-ModeUi ([bool]$pi.IsShuffleActive) $rep
    }
    $script:ui.PlayBtn.Content = if ($script:Playing) { $GlyphPause } else { $GlyphPlay }
    $script:ui.PlayBtn.ToolTip = if ($script:Playing) { 'Pausa' } else { 'Riproduci' }

    $tl = $s.GetTimelineProperties()
    $script:Dur = $tl.EndTime
    $pos = $tl.Position
    if ($script:Playing -and $tl.LastUpdatedTime.Year -gt 2000) {
        $elapsed = [DateTimeOffset]::Now - $tl.LastUpdatedTime
        if ($elapsed.TotalSeconds -gt 0) { $pos = $pos + $elapsed }
    }
    $script:BasePos = $pos
    $script:BaseTime = [DateTime]::Now
}

function Update-Progress {
    $pos = $script:BasePos
    if ($script:Playing) { $pos = $pos + ([DateTime]::Now - $script:BaseTime) }
    if ($script:Dur.TotalSeconds -gt 0 -and $pos -gt $script:Dur) { $pos = $script:Dur }
    $ratio = if ($script:Dur.TotalSeconds -gt 0) { $pos.TotalSeconds / $script:Dur.TotalSeconds } else { 0 }
    $script:ui.Fill.Width = [math]::Max(0.0, [math]::Min(1.0, $ratio)) * $script:ui.Track.ActualWidth
    $script:ui.PosText.Text = Format-Time $pos
    $script:ui.DurText.Text = Format-Time $script:Dur
}

function Invoke-Refresh { try { Update-Media } catch { }; Update-Progress }

function Invoke-Soon {
    # piccolo ritardo per lasciare a Spotify il tempo di aggiornare lo stato
    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds(350)
    $t.add_Tick({ param($sender) $sender.Stop(); Invoke-Refresh })
    $t.Start()
}

# --- Eventi -----------------------------------------------------------------
$ui.PlayBtn.add_Click({
    if ($script:Session) {
        $null = $script:Session.TryTogglePlayPauseAsync()
        $script:Playing = -not $script:Playing
        $script:ui.PlayBtn.Content = if ($script:Playing) { $GlyphPause } else { $GlyphPlay }
        Invoke-Soon
    } else { try { Start-Process 'spotify:' } catch { } }
})
$ui.NextBtn.add_Click({ if ($script:Session) { $null = $script:Session.TrySkipNextAsync(); Invoke-Soon } })
$ui.PrevBtn.add_Click({ if ($script:Session) { $null = $script:Session.TrySkipPreviousAsync(); Invoke-Soon } })
$ui.CloseBtn.add_Click({ Hide-Widget })

$ui.ShuffleBtn.add_Click({
    if (-not $script:Session) { return }
    $new = -not $script:Shuffle
    $null = $script:Session.TryChangeShuffleActiveAsync($new)
    $script:ModeHoldUntil = [DateTime]::Now.AddSeconds(1.5)
    Set-ModeUi $new $script:Repeat
})
$ui.RepeatBtn.add_Click({
    if (-not $script:Session) { return }
    # stesso ciclo di Spotify: disattivato -> ripeti playlist -> ripeti brano
    $next = switch ($script:Repeat) { 'None' { 'List' } 'List' { 'Track' } default { 'None' } }
    $null = $script:Session.TryChangeAutoRepeatModeAsync([Windows.Media.MediaPlaybackAutoRepeatMode]::$next)
    $script:ModeHoldUntil = [DateTime]::Now.AddSeconds(1.5)
    Set-ModeUi $script:Shuffle $next
})
$ui.LikeBtn.add_Click({ Switch-Like })
$ui.AddBtn.add_Click({ Open-PlaylistPicker })

$ui.Cover.add_MouseLeftButtonUp({
    # click sulla copertina: porta Spotify in primo piano / lo avvia
    try { Start-Process 'spotify:' } catch { }
})

$ui.Track.add_MouseLeftButtonDown({
    param($sender, $e)
    $e.Handled = $true
    if ($script:Session -and $script:Dur.TotalSeconds -gt 0) {
        $ratio = [math]::Max(0.0, [math]::Min(1.0, $e.GetPosition($sender).X / $sender.ActualWidth))
        $ticks = [long]($script:Dur.Ticks * $ratio)
        $null = $script:Session.TryChangePlaybackPositionAsync($ticks)
        $script:BasePos = [TimeSpan]::FromTicks($ticks)
        $script:BaseTime = [DateTime]::Now
        Update-Progress
    }
})
$ui.Track.add_MouseEnter({ $script:ui.Fill.Background = New-Object System.Windows.Media.SolidColorBrush($Green) })
$ui.Track.add_MouseLeave({ $script:ui.Fill.Background = [System.Windows.Media.Brushes]::White })

$ui.Card.add_MouseEnter({ $script:ui.CloseBtn.Opacity = 1 })
$ui.Card.add_MouseLeave({ $script:ui.CloseBtn.Opacity = 0 })

$window.add_MouseLeftButtonDown({
    param($sender, $e)
    if ($e.Handled) { return }
    try { $window.DragMove() } catch { }
    $script:Settings.Left = [int]$window.Left
    $script:Settings.Top = [int]$window.Top
    Save-Settings
})

# --- Menu tasto destro --------------------------------------------------------
$menu = New-Object System.Windows.Controls.ContextMenu
$miTop = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Sempre in primo piano'; IsCheckable = $true; IsChecked = [bool]$script:Settings.Topmost }
$miStart = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Avvia con Windows'; IsCheckable = $true; IsChecked = (Test-Path $script:StartupLnk) }
$miOpen = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Apri Spotify' }
$script:MiAccount = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Collega account Spotify...' }
$miHide = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Nascondi (resta vicino all''orologio)' }
$miClose = New-Object System.Windows.Controls.MenuItem -Property @{ Header = 'Esci' }
[void]$menu.Items.Add($miOpen)
[void]$menu.Items.Add($script:MiAccount)
[void]$menu.Items.Add((New-Object System.Windows.Controls.Separator))
[void]$menu.Items.Add($miTop)
[void]$menu.Items.Add($miStart)
[void]$menu.Items.Add((New-Object System.Windows.Controls.Separator))
[void]$menu.Items.Add($miHide)
[void]$menu.Items.Add($miClose)
$ui.Card.ContextMenu = $menu

function Set-Topmost([bool]$On) {
    $script:Settings.Topmost = $On
    $window.Topmost = $On
    $miTop.IsChecked = $On
    if ($script:TrayTop) { $script:TrayTop.Checked = $On }
    Save-Settings
}

function Set-Startup([bool]$On) {
    try {
        if ($On) {
            $vbs = Join-Path $PSScriptRoot 'Avvia widget.vbs'
            $sh = New-Object -ComObject WScript.Shell
            $lnk = $sh.CreateShortcut($script:StartupLnk)
            $lnk.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
            $lnk.Arguments = '"' + $vbs + '"'
            $lnk.WorkingDirectory = $PSScriptRoot
            $lnk.Description = 'Spotify Widget'
            $lnk.Save()
        } elseif (Test-Path $script:StartupLnk) {
            Remove-Item $script:StartupLnk -Force
        }
    } catch { }
    $now = Test-Path $script:StartupLnk
    $miStart.IsChecked = $now
    if ($script:TrayStart) { $script:TrayStart.Checked = $now }
}

function Show-Widget { $window.Show(); $window.Activate() | Out-Null }
function Hide-Widget { $window.Hide() }
function Switch-Widget { if ($window.IsVisible) { Hide-Widget } else { Show-Widget } }
function Exit-Widget {
    if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
    $window.Close()
}

$miTop.add_Click({ Set-Topmost $miTop.IsChecked })
$miStart.add_Click({ Set-Startup $miStart.IsChecked })
$miOpen.add_Click({ try { Start-Process 'spotify:' } catch { } })
$script:MiAccount.add_Click({ Show-AuthWindow })
$miHide.add_Click({ Hide-Widget })
$miClose.add_Click({ Exit-Widget })

# --- Icona vicino all'orologio (area di notifica) -----------------------------
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $g.FillEllipse((New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(0x1D, 0xB9, 0x54))), 1, 1, 30, 30)
    $font = New-Object System.Drawing.Font('Segoe MDL2 Assets', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = 'Center'; $fmt.LineAlignment = 'Center'
    $g.DrawString([string][char]0xE8D6, $font, [System.Drawing.Brushes]::Black, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $fmt)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Tray = $null
if (-not $Snapshot) {
    $script:Tray = New-Object System.Windows.Forms.NotifyIcon
    $script:Tray.Icon = New-TrayIcon
    $script:Tray.Text = 'Spotify Widget'

    $tm = New-Object System.Windows.Forms.ContextMenuStrip
    $tShow = $tm.Items.Add('Mostra / nascondi widget')
    $tShow.Font = New-Object System.Drawing.Font($tShow.Font, [System.Drawing.FontStyle]::Bold)
    [void]$tm.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $tPlay = $tm.Items.Add('Play / pausa')
    $tNext = $tm.Items.Add('Brano successivo')
    $tPrev = $tm.Items.Add('Brano precedente')
    [void]$tm.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $script:TrayAccount = $tm.Items.Add('Collega account Spotify...')
    $script:TrayAccount.add_Click({ Show-AuthWindow })
    $script:TrayTop = New-Object System.Windows.Forms.ToolStripMenuItem('Sempre in primo piano')
    $script:TrayTop.Checked = [bool]$script:Settings.Topmost
    $script:TrayStart = New-Object System.Windows.Forms.ToolStripMenuItem('Avvia con Windows')
    $script:TrayStart.Checked = (Test-Path $script:StartupLnk)
    [void]$tm.Items.Add($script:TrayTop)
    [void]$tm.Items.Add($script:TrayStart)
    [void]$tm.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $tExit = $tm.Items.Add('Esci')
    $script:Tray.ContextMenuStrip = $tm

    $tShow.add_Click({ Switch-Widget })
    $tPlay.add_Click({ $script:ui.PlayBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) })
    $tNext.add_Click({ if ($script:Session) { $null = $script:Session.TrySkipNextAsync(); Invoke-Soon } })
    $tPrev.add_Click({ if ($script:Session) { $null = $script:Session.TrySkipPreviousAsync(); Invoke-Soon } })
    $script:TrayTop.add_Click({ Set-Topmost (-not $script:Settings.Topmost) })
    $script:TrayStart.add_Click({ Set-Startup (-not (Test-Path $script:StartupLnk)) })
    $tExit.add_Click({ Exit-Widget })
    $script:Tray.add_MouseClick({
        param($sender, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Switch-Widget }
    })
    $script:Tray.Visible = $true
}

function Set-TrayText([string]$Text) {
    if (-not $script:Tray) { return }
    if ($Text.Length -gt 63) { $Text = $Text.Substring(0, 60) + '...' }
    $script:Tray.Text = $Text
}

# --- Posizione iniziale -------------------------------------------------------
$window.Topmost = [bool]$script:Settings.Topmost
$wa = [System.Windows.SystemParameters]::WorkArea
$vl = [System.Windows.SystemParameters]::VirtualScreenLeft
$vt = [System.Windows.SystemParameters]::VirtualScreenTop
$vw = [System.Windows.SystemParameters]::VirtualScreenWidth
$vh = [System.Windows.SystemParameters]::VirtualScreenHeight
$left = $script:Settings.Left; $top = $script:Settings.Top
if ($null -eq $left -or $null -eq $top -or $left -lt $vl - 100 -or $left -gt $vl + $vw - 100 -or $top -lt $vt - 20 -or $top -gt $vt + $vh - 60) {
    $left = $wa.Right - 360 - 16
    $top = $wa.Bottom - 136 - 16
}
$window.WindowStartupLocation = 'Manual'
$window.Left = $left
$window.Top = $top

# --- Timer --------------------------------------------------------------------
$mediaTimer = New-Object System.Windows.Threading.DispatcherTimer
$mediaTimer.Interval = [TimeSpan]::FromMilliseconds(1000)
$mediaTimer.add_Tick({ try { Update-Media } catch { }; try { Step-TrackLookup } catch { } })

# risposte delle richieste alla Web API (asincrone)
$apiTimer = New-Object System.Windows.Threading.DispatcherTimer
$apiTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$apiTimer.add_Tick({ try { Step-Pending } catch { } })

$progressTimer = New-Object System.Windows.Threading.DispatcherTimer
$progressTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$progressTimer.add_Tick({ try { Update-Progress } catch { } })

$window.add_Loaded({
    Set-Idle
    Update-AccountUi
    Invoke-Refresh
    $mediaTimer.Start()
    $progressTimer.Start()
    $apiTimer.Start()
    if ($Snapshot) {
        # modalita' diagnostica: salva un'immagine del widget e chiude
        $st = New-Object System.Windows.Threading.DispatcherTimer
        $st.Interval = [TimeSpan]::FromSeconds(5)
        $st.add_Tick({
            param($sender) $sender.Stop()
            Update-Progress
            $root = $window.Content
            $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]$root.ActualWidth, [int]$root.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
            $rtb.Render($root)
            $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
            $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
            $fs = [System.IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Close()
            [Console]::WriteLine("Track=$($script:ui.Track.ActualWidth) Fill=$($script:ui.Fill.Width) Dur=$($script:Dur) Pos=$($script:ui.PosText.Text)")
            $window.Close()
        })
        $st.Start()
    }
})
$window.add_Closed({ $mediaTimer.Stop(); $progressTimer.Stop(); $apiTimer.Stop(); Stop-Login; if ($script:AuthWin) { $script:AuthWin.Close() } })

$app = New-Object System.Windows.Application
$app.ShutdownMode = 'OnMainWindowClose'
[void]$app.Run($window)
