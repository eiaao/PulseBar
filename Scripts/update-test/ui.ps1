# 操作测试应用的界面，不动鼠标键盘。从标准输入逐行读命令，每条回一行 JSON。
#   texts <PID>               所有窗口里的文字和按钮名
#   click <PID> <按钮名>      点一下；没有这个按钮、按钮不能点时返回 false
#   end <PID>                 把配置窗口滚到底
#   shot <PID> <标题> <文件>  按标题截一个窗口，不受遮挡影响
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing.Common
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Win {
    [DllImport("user32")] public static extern bool PrintWindow(IntPtr w, IntPtr dc, int flags);
    [DllImport("user32")] public static extern bool GetWindowRect(IntPtr w, out Rect r);
    [DllImport("user32")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
    public struct Rect { public int L, T, R, B; }
}
'@
[void][Win]::SetProcessDpiAwarenessContext(-4)
$A = [System.Windows.Automation.AutomationElement]
$all = [System.Windows.Automation.Condition]::TrueCondition
function Windows($id) { $A::RootElement.FindAll('Children', [System.Windows.Automation.PropertyCondition]::new($A::ProcessIdProperty, [int]$id)) }
function Elements($id) { foreach ($w in Windows $id) { $w.FindAll('Descendants', $all) } }
[Console]::OutputEncoding = [Console]::InputEncoding = [Text.Encoding]::UTF8
while ($line = [Console]::In.ReadLine()) {
    $command, $id, $rest = $line -split "`t"
    $rest = @($rest)
    $result = try {
        switch ($command) {
            'texts' { , @(Elements $id | ForEach-Object { $_.Current.Name } | Where-Object { $_ } | Select-Object -Unique) }
            'click' {
                $button = Elements $id | Where-Object { $_.Current.Name -eq $rest[0] -and $_.Current.ControlType.ProgrammaticName -eq 'ControlType.Button' } | Select-Object -First 1
                if ($button -and $button.Current.IsEnabled) { $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); $true } else { $false }
            }
            'end' {
                Elements $id | ForEach-Object { $p = $null; if ($_.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$p) -and $p.Current.VerticallyScrollable) { $p.SetScrollPercent(-1, 100) } }
                $true
            }
            'shot' {
                $window = Windows $id | Where-Object { $_.Current.Name -eq $rest[0] } | Select-Object -First 1
                $handle = [IntPtr]$window.Current.NativeWindowHandle
                $r = [Win+Rect]::new(); [void][Win]::GetWindowRect($handle, [ref]$r)
                $image = [Drawing.Bitmap]::new($r.R - $r.L, $r.B - $r.T)
                $canvas = [Drawing.Graphics]::FromImage($image); $dc = $canvas.GetHdc()
                [void][Win]::PrintWindow($handle, $dc, 2)
                $canvas.ReleaseHdc($dc); $image.Save($rest[1]); $true
            }
        }
    } catch { "error: $_" }
    [Console]::Out.WriteLine((ConvertTo-Json $result -Compress))
}
