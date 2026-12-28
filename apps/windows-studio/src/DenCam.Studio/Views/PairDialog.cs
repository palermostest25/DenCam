using DenCam.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using QRCoder;
using Windows.ApplicationModel.DataTransfer;

namespace DenCam.Studio.Views;

static class PairDialog
{
    public static async Task Show()
    {
        var core = App.Core;
        var addresses = LocalNetwork.Addresses();
        if (addresses.Count == 0) { await Ui.Tell("This computer is not on a network", "Join the same Wi-Fi as your phones, then add the camera again."); return; }
        var before = core.Cameras.ToDictionary(c => c.Id, c => c.Paired.PairedAt);
        PairingOffer offer = null!;
        var qr = new Image { Width = 260, Height = 260 };
        var manual = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontFamily = new("Consolas") };
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = App.Brush("Muted") };
        var pick = new ComboBox { Header = "Network shared with the phones", HorizontalAlignment = HorizontalAlignment.Stretch };
        foreach (var a in addresses) pick.Items.Add($"{a.Interface}, {a.Ip}");

        async void Renew()
        {
            // The chosen network goes first, the others follow as fallbacks.
            var hosts = addresses.Skip(pick.SelectedIndex).Take(1).Concat(addresses.Where((_, i) => i != pick.SelectedIndex)).Select(a => a.Ip).ToList();
            offer = core.Pairing.Create(hosts, core.Port, core.Identity.Fingerprint, core.Settings.Name);
            using var data = new QRCodeGenerator().CreateQrCode(offer.Uri, QRCodeGenerator.ECCLevel.M);
            var bitmap = new BitmapImage();
            using var stream = new MemoryStream(new PngByteQRCode(data).GetGraphic(10));
            await bitmap.SetSourceAsync(stream.AsRandomAccessStream());
            qr.Source = bitmap;
            manual.Text = $"Address  {hosts[0]}:{core.Port}\nCode     {offer.Code[..4]}-{offer.Code[4..]}\nID       {Protocol.ShortFingerprint(core.Identity.Fingerprint)}";
        }
        pick.SelectionChanged += (_, _) => Renew();
        pick.SelectedIndex = 0;

        var copy = new Button { Content = "Copy link" };
        AutomationProperties.SetAutomationId(copy, "CopyPairLink");
        copy.Click += (_, _) => { var d = new DataPackage(); d.SetText(offer.Uri); Clipboard.SetContent(d); copy.Content = "Copied"; };
        var panel = new StackPanel { Spacing = 14, Width = 440 };
        foreach (var e in (UIElement[])[
            new TextBlock { Text = "On the phone, open DenCam, go to Setup and choose Scan code.", TextWrapping = TextWrapping.Wrap },
            new Border { Child = qr, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.White), Padding = new(8), CornerRadius = new(8), HorizontalAlignment = HorizontalAlignment.Center },
            pick, new TextBlock { Text = "Or choose Enter by hand on the phone and compare the ID:", TextWrapping = TextWrapping.Wrap, Foreground = App.Brush("Muted") }, manual, copy, status]) panel.Children.Add(e);
        var dialog = new ContentDialog { XamlRoot = App.Window.Root, Title = "Add a camera", Content = new ScrollViewer { Content = panel }, CloseButtonText = "Cancel" };

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(300) };
        timer.Tick += (_, _) =>
        {
            if (core.Cameras.FirstOrDefault(c => !before.TryGetValue(c.Id, out var at) || at != c.Paired.PairedAt) is { } added)
            {
                status.Text = $"{added.Name} is paired. It reconnects by itself from now on.";
                status.Foreground = App.Brush("Ok");
                dialog.CloseButtonText = "Done";
                timer.Stop();
            }
            else if (core.Pairing.Current is { } o) status.Text = $"Waiting for the phone. This code works once and expires in {(o.Expires - DateTimeOffset.UtcNow):m\\:ss}.";
            else Renew();
        };
        timer.Start();
        await dialog.ShowAsync();
        timer.Stop();
        core.Pairing.Withdraw();
    }
}
