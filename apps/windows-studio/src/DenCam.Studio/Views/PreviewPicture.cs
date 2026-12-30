using DenCam.Core;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace DenCam.Studio.Views;

/// <summary>Draws the newest picture of one camera into one image. Decodes away from the window's thread and reuses one bitmap, because pictures come up to 30 times a second.</summary>
sealed class PreviewPicture(Image target, Camera camera, Action? drawn = null)
{
    WriteableBitmap? bitmap;
    long shown;
    bool decoding, closed;

    public void Open() => closed = false;
    /// <summary>Nothing is drawn after this, not even a picture that is being decoded now.</summary>
    public void Close() => closed = true;

    /// <summary>Call on the window's thread, as often as you like.</summary>
    public async void Draw()
    {
        if (decoding) return; // the loop below takes the newest picture when it is done
        decoding = true;
        try
        {
            while (!closed && camera.PreviewCount != shown)
            {
                shown = camera.PreviewCount;
                if (camera.Preview is not { } jpeg) continue;
                var rotation = camera.PreviewRotation;
                var (pixels, width, height) = await Task.Run(() => Decode(jpeg, rotation));
                if (closed) return;
                if (bitmap?.PixelWidth != width || bitmap.PixelHeight != height) target.Source = bitmap = new WriteableBitmap(width, height);
                pixels.CopyTo(bitmap.PixelBuffer);
                bitmap.Invalidate();
                drawn?.Invoke();
            }
        }
        catch (Exception e) { App.Core.Log($"Preview could not be drawn: {e.Message}"); }
        finally { decoding = false; }
    }

    static async Task<(byte[] Pixels, int Width, int Height)> Decode(byte[] jpeg, int rotation)
    {
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(jpeg.AsBuffer());
        stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(stream);
        var turn = new BitmapTransform { Rotation = rotation switch { 90 => BitmapRotation.Clockwise90Degrees, 180 => BitmapRotation.Clockwise180Degrees, 270 => BitmapRotation.Clockwise270Degrees, _ => BitmapRotation.None } };
        var data = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, turn, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        int w = (int)decoder.PixelWidth, h = (int)decoder.PixelHeight;
        return rotation is 90 or 270 ? (data.DetachPixelData(), h, w) : (data.DetachPixelData(), w, h);
    }
}
