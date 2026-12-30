#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
Add-Type -Path (Join-Path $PSScriptRoot 'manual-backup.cs')
[xml]$layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
 Title="TopSAP Guard · 备用密码" Width="490" SizeToContent="Height"
 ResizeMode="NoResize" WindowStartupLocation="CenterScreen" FontFamily="Microsoft YaHei UI" FontSize="14">
 <StackPanel Margin="26">
  <TextBlock FontSize="20" FontWeight="SemiBold" Text="设置备用密码"/>
  <TextBlock Margin="0,10,0,16" TextWrapping="Wrap" Text="请按安全接入登录页原样填写，网关如有端口请一并填写。每个 Windows 用户可保存一组，重新保存会替换上一组。"/>
  <TextBlock Text="网关地址"/><TextBox Name="Gateway" Padding="6" Margin="0,4,0,12" MaxLength="512"/>
  <TextBlock Text="VPN 用户名"/><TextBox Name="Account" Padding="6" Margin="0,4,0,12" MaxLength="256"/>
  <TextBlock Text="备用密码"/><PasswordBox Name="Secret" Padding="6" Margin="0,4,0,12" MaxLength="1280"/>
  <TextBlock Text="再次输入密码"/><PasswordBox Name="Repeat" Padding="6" Margin="0,4,0,12" MaxLength="1280"/>
  <TextBlock TextWrapping="Wrap" Foreground="#43516A" Text="保存到本机当前用户的 Windows 凭据管理器。仅当网关和用户名匹配、密码框为空且无人操作时，允许守护程序自动补填并登录。"/>
  <TextBlock Name="Notice" Margin="0,10,0,10" Foreground="#9C3414" TextWrapping="Wrap"/>
  <DockPanel LastChildFill="False">
   <Button Name="Remove" Content="删除备用密码" Padding="10,6"/>
   <Button Name="Save" Content="保存并启用" DockPanel.Dock="Right" Padding="14,6" IsDefault="True"/>
   <Button Content="取消" DockPanel.Dock="Right" Padding="12,6" IsCancel="True" Margin="0,0,8,0"/>
  </DockPanel>
 </StackPanel>
</Window>
'@
$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $layout))
$gateway = $window.FindName('Gateway')
$account = $window.FindName('Account')
$secret = $window.FindName('Secret')
$repeat = $window.FindName('Repeat')
$notice = $window.FindName('Notice')
$window.FindName('Save').Add_Click({
    $value = $secret.SecurePassword
    try {
        if (-not $gateway.Text.Trim() -or -not $account.Text.Trim() -or -not $value.Length) {
            $notice.Text = '请填写网关、用户名和密码。'
            return
        }
        if (-not [string]::Equals($secret.Password,$repeat.Password,[StringComparison]::Ordinal)) {
            $notice.Text = '两次输入的密码不一致，请重新确认。'
            return
        }
        [TopSapManualBackup]::Save($gateway.Text.Trim(),$account.Text.Trim(),$value)
        [void][Windows.MessageBox]::Show($window,'备用密码已保存。登录时由客户端验证。','TopSAP Guard')
        $window.Close()
    } catch { $notice.Text = '保存失败，请检查当前 Windows 用户的凭据管理器。' }
    finally { $value.Dispose() }
})
$window.FindName('Remove').Add_Click({
    if ([Windows.MessageBox]::Show($window,'删除当前 Windows 用户的 TopSAP Guard 备用密码？','确认删除','YesNo','Question') -ne 'Yes') { return }
    try {
        [TopSapManualBackup]::Remove()
        $secret.Clear()
        $repeat.Clear()
        $notice.Text = '本机当前用户的备用密码已删除。'
    } catch { $notice.Text = '删除失败，请检查 Windows 凭据管理器。' }
})
[void]$window.ShowDialog()
