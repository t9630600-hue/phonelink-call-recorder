# Расшифровка записей звонков в текст и обрезка гудков в начале.
# Работает в фоне: раз в минуту ищет MP3 без .txt рядом, отправляет на сервер с GPU (Whisper),
# получает текст разговора («[00:12] Собеседник: …» / «[00:15] Вы: …») и время ответа,
# обрезает гудки до момента ответа и сдвигает время в тексте.
# Настройки в config.json: TranscribeHost (например "user@192.168.1.10"; пусто — выключено),
# TranscribeDir (папка на сервере с transcribe_call.py), TranscribePython.
param(
  [string]$OutDir = (Join-Path ([Environment]::GetFolderPath('MyMusic')) 'Call Recordings'),
  [string]$Ffmpeg = '',
  [string]$TranscribeHost = '',
  [string]$TranscribeDir = '~/callrec',
  [string]$TranscribePython = 'python3',
  [bool]$TrimRinging = $true,
  [int]$TranscribeSinceDays = 30,     # старые записи (раньше N дней) не трогать
  [switch]$Once                       # обработать очередь один раз и выйти
)
$ErrorActionPreference = 'Stop'
$cfgFile = Join-Path $PSScriptRoot 'config.json'
if (Test-Path $cfgFile) {
  $cfg = Get-Content $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
  foreach ($p in $cfg.PSObject.Properties) {
    if ((Get-Variable $p.Name -Scope Local -ErrorAction SilentlyContinue) -and -not $PSBoundParameters.ContainsKey($p.Name)) {
      Set-Variable -Name $p.Name -Value $p.Value
    }
  }
}
if (-not $Ffmpeg) {
  $local = Join-Path $PSScriptRoot 'ffmpeg.exe'
  $Ffmpeg = if (Test-Path $local) { $local } else { (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue).Source }
}
$LogFile = Join-Path $PSScriptRoot 'Transcribe.log'
function Write-Log($m) { $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $m; Add-Content -Path $LogFile -Value $line -Encoding UTF8; Write-Host $line }
if (-not $TranscribeHost) { Write-Log 'TranscribeHost не задан в config.json — расшифровка выключена'; exit }

$mutex = New-Object System.Threading.Mutex($false, 'Global\CallRecorder_Transcriber')
if (-not $mutex.WaitOne(0)) { exit }

$ssh = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10')

# Секунды → «MM:SS»
function Format-Time([double]$s) { $s = [math]::Max(0, [int][math]::Floor($s)); '{0:00}:{1:00}' -f [math]::Floor($s / 60), ($s % 60) }

function Invoke-One($mp3) {
  $txt = [IO.Path]::ChangeExtension($mp3.FullName, '.txt')
  $id = [guid]::NewGuid().ToString('N').Substring(0, 12)
  $remoteIn = "$TranscribeDir/inbox/$id.mp3"; $remoteOut = "$TranscribeDir/inbox/$id.txt"
  & ssh @ssh $TranscribeHost "mkdir -p $TranscribeDir/inbox"
  if ($LASTEXITCODE) { throw "сервер $TranscribeHost недоступен" }
  & scp -q @ssh $mp3.FullName "${TranscribeHost}:$remoteIn"
  if ($LASTEXITCODE) { throw 'не удалось отправить файл на сервер' }
  $json = & ssh @ssh $TranscribeHost "cd $TranscribeDir && $TranscribePython transcribe_call.py inbox/$id.mp3 inbox/$id.txt 2>/dev/null | tail -n 1"
  if ($LASTEXITCODE) { throw 'ошибка распознавания на сервере' }
  $tmpTxt = Join-Path $env:TEMP "$id.txt"
  & scp -q @ssh "${TranscribeHost}:$remoteOut" $tmpTxt
  & ssh @ssh $TranscribeHost "rm -f $remoteIn $remoteOut"
  if (-not (Test-Path $tmpTxt)) { throw 'сервер не вернул текст' }
  $info = $json | ConvertFrom-Json
  $text = [IO.File]::ReadAllText($tmpTxt, [Text.Encoding]::UTF8); Remove-Item $tmpTxt -Force

  # Обрезка гудков: начало записи — за секунду до первой реплики
  $cut = 0
  if ($TrimRinging -and $null -ne $info.answer -and [double]$info.answer -gt 3) {
    $cut = [math]::Floor(([double]$info.answer - 1) * 10) / 10
    $tmpMp3 = Join-Path $env:TEMP "$id.mp3"
    $cs = $cut.ToString([Globalization.CultureInfo]::InvariantCulture)
    & $Ffmpeg -hide_banner -loglevel error -y -ss $cs -i $mp3.FullName -c copy $tmpMp3
    if ($LASTEXITCODE -eq 0 -and (Test-Path $tmpMp3) -and (Get-Item $tmpMp3).Length -gt 10KB) {
      $time = $mp3.LastWriteTime
      Move-Item -Force $tmpMp3 $mp3.FullName
      (Get-Item $mp3.FullName).LastWriteTime = $time
      # сдвиг времени в тексте
      $text = [regex]::Replace($text, '^\[(\d+):(\d\d)\]', {
          param($m) '[' + (Format-Time ([int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value - $cut)) + ']' }, 'Multiline')
    } else { $cut = 0; Remove-Item $tmpMp3 -Force -ErrorAction SilentlyContinue }
  }
  if ($cut) { $text = $text.TrimEnd() + "`n# Гудки в начале обрезаны: $([math]::Round($cut)) с`n" }
  [IO.File]::WriteAllText($txt, $text, (New-Object Text.UTF8Encoding $true))
  Write-Log ('Готово: {0} — реплик {1}{2}' -f $mp3.Name, $info.segments, $(if ($cut) { ", гудки обрезаны ($([math]::Round($cut)) с)" } else { '' }))
}

Write-Log 'Расшифровка звонков запущена'
$fails = @{}
while ($true) {
  try {
    $since = (Get-Date).AddDays(-$TranscribeSinceDays)
    $queue = Get-ChildItem $OutDir -Recurse -File -Filter *.mp3 -ErrorAction SilentlyContinue |
      Where-Object { $_.LastWriteTime -gt $since -and $_.LastWriteTime -lt (Get-Date).AddSeconds(-30) -and
                     -not (Test-Path ([IO.Path]::ChangeExtension($_.FullName, '.txt'))) -and ($fails[$_.FullName] -lt 3) } |
      Sort-Object LastWriteTime -Descending      # сначала свежие звонки
    foreach ($f in $queue) {
      try { Invoke-One $f }
      catch { $fails[$f.FullName] = 1 + $fails[$f.FullName]; Write-Log "Не получилось ($($f.Name)): $($_.Exception.Message)"; break }
    }
  } catch { Write-Log "Ошибка: $($_.Exception.Message)" }
  if ($Once) { break }
  Start-Sleep -Seconds 60
}
