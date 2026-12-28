param(
    [Parameter(Mandatory = $true)]
    [string]$AppDir
)

$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path $AppDir 'MainWindow.xaml.cs'
if (-not (Test-Path $sourcePath)) {
    throw "Не найден файл MainWindow.xaml.cs: $sourcePath"
}

$source = [IO.File]::ReadAllText($sourcePath)

$unionPattern = '(?s)\[StructLayout\(LayoutKind\.Explicit\)\]\s*private struct InputUnion\s*\{\s*\[FieldOffset\(0\)\]\s*public KeyboardInput Keyboard;\s*\}'

$newUnion = @'
    // INPUT is a union of MOUSEINPUT, KEYBDINPUT and HARDWAREINPUT.
    // Including MOUSEINPUT gives the native INPUT size expected by SendInput.
    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int Dx;
        public int Dy;
        public uint MouseData;
        public uint Flags;
        public uint Time;
        public UIntPtr ExtraInfo;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MouseInput Mouse;
        [FieldOffset(0)] public KeyboardInput Keyboard;
    }
'@

if (-not $source.Contains('private struct MouseInput')) {
    $updated = [regex]::Replace($source, $unionPattern, $newUnion.Trim())
    if ($updated -eq $source) {
        throw 'Не удалось найти исходную структуру InputUnion. Патч остановлен, исходник не изменён.'
    }
    $source = $updated
}

$pastePattern = '(?s)    private bool PasteToTarget\(string text\)\s*\{.*?\n    \}\s*\n\s*    private static NativeInput KeyInput'
$pasteReplacement = @'
    private bool PasteToTarget(string text)
    {
        try
        {
            System.Windows.Clipboard.SetText(text);

            if (_targetWindow != IntPtr.Zero && IsWindow(_targetWindow))
            {
                if (GetForegroundWindow() != _targetWindow)
                {
                    SetForegroundWindow(_targetWindow);
                    System.Threading.Thread.Sleep(100);
                }
            }

            var inputs = new[]
            {
                KeyInput(VkControl, keyUp: false),
                KeyInput(VkV, keyUp: false),
                KeyInput(VkV, keyUp: true),
                KeyInput(VkControl, keyUp: true)
            };

            // INPUT is 40 bytes in a 64-bit process and 28 bytes in a 32-bit process.
            var inputSize = Marshal.SizeOf<NativeInput>();
            var expectedSize = IntPtr.Size == 8 ? 40 : 28;
            if (inputSize != expectedSize)
                throw new InvalidOperationException($"Некорректный размер INPUT: {inputSize}, ожидалось {expectedSize}.");

            var sent = SendInput((uint)inputs.Length, inputs, inputSize);
            if (sent == (uint)inputs.Length) return true;

            // Best-effort release if Windows accepted only part of the key sequence.
            var releases = new[]
            {
                KeyInput(VkV, keyUp: true),
                KeyInput(VkControl, keyUp: true)
            };
            SendInput((uint)releases.Length, releases, inputSize);
            SetStatus($"Windows не приняла команду вставки (SendInput: {sent}/{inputs.Length}, ошибка {Marshal.GetLastWin32Error()}). Текст остался в буфере обмена.");
            return false;
        }
        catch (Exception ex)
        {
            SetStatus("Не удалось вставить текст: " + ex.Message);
            return false;
        }
    }

    private static NativeInput KeyInput
'@

$updated = [regex]::Replace($source, $pastePattern, $pasteReplacement, 1)
if ($updated -eq $source) {
    throw 'Не удалось заменить PasteToTarget. Исходник не изменён.'
}
$source = $updated

$hookPattern = '(?s)    private IntPtr KeyboardHookCallback\(int nCode, IntPtr wParam, IntPtr lParam\)\s*\{.*?\n    \}\s*\n\s*    private IntPtr WndProc'
$hookReplacement = @'
    private IntPtr KeyboardHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            var data = Marshal.PtrToStructure<KeyboardHookData>(lParam);
            if (data.VkCode == VkRightControl && (data.Flags & LlkhfInjected) == 0)
            {
                var message = wParam.ToInt32();
                var isDown = message == WmKeyDown || message == WmSysKeyDown;
                var isUp = message == WmKeyUp || message == WmSysKeyUp;

                // Only swallow a matched down/up pair. An orphan key-up must be passed
                // through to Windows; otherwise Ctrl can remain logically pressed.
                if (isDown)
                {
                    if (!_rightCtrlDown)
                    {
                        _rightCtrlDown = true;
                        _targetWindow = GetForegroundWindow();
                        Dispatcher.BeginInvoke(new Action(async () => await StartRecordingAsync(compact: true)));
                    }
                    return new IntPtr(1);
                }

                if (isUp && _rightCtrlDown)
                {
                    _rightCtrlDown = false;
                    Dispatcher.BeginInvoke(new Action(() => StopRecording(paste: true, cancelled: false)));
                    return new IntPtr(1);
                }
            }
        }
        return CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
    }

    private IntPtr WndProc
'@

$updated = [regex]::Replace($source, $hookPattern, $hookReplacement, 1)
if ($updated -eq $source) {
    throw 'Не удалось заменить KeyboardHookCallback. Исходник не изменён.'
}
$source = $updated

$nl = [Environment]::NewLine
$cleanupMarker = '    private void Cleanup()' + $nl + '    {' + $nl
if (-not $source.Contains('        _rightCtrlDown = false;') -and $source.Contains($cleanupMarker)) {
    $source = $source.Replace(
        $cleanupMarker,
        $cleanupMarker + '        _rightCtrlDown = false;' + $nl
    )
}

[IO.File]::WriteAllText($sourcePath, $source, [System.Text.UTF8Encoding]::new($false))

if (-not $source.Contains('private struct MouseInput') -or
    -not $source.Contains('var expectedSize = IntPtr.Size == 8 ? 40 : 28;') -or
    -not $source.Contains('var isUp = message == WmKeyUp || message == WmSysKeyUp;')) {
    throw 'Контрольная проверка патча не пройдена.'
}

Write-Host 'Keyboard/paste fixes applied.'
