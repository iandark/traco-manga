using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Graphics.DirectX;
using Microsoft.UI.Composition;
using Traco.Decoding;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Direct3D;
using Windows.Win32.Graphics.Direct3D11;
using Windows.Win32.Graphics.Dxgi.Common;
using WinRT;

namespace Traco.Reading;

/// <summary>
/// Puts decoded pages on the graphics card, as surfaces of the compositor of Windows. It scrolls and scales them
/// by itself: a page that is still costs nothing, and scrolling does not wait for the app.
/// </summary>
internal sealed unsafe class PageCanvas : IDisposable
{
    // microsoft.ui.composition.interop.h
    private static readonly Guid CompositorInterop = new("FAB19398-6D19-4D8A-B752-8F096C396069");
    private static readonly Guid DrawingSurfaceInterop = new("2D6355C2-AD57-4EAE-92E4-4C3EFF65D578");

    private readonly Compositor compositor;
    private readonly CompositionGraphicsDevice graphics;
    private readonly Lock drawing = new();
    private ID3D11Device* device;
    private ID3D11DeviceContext* context;

    public PageCanvas(Compositor compositor)
    {
        this.compositor = compositor;
        ID3D11Device* created;
        ID3D11DeviceContext* immediate;
        var result = CreateDevice(D3D_DRIVER_TYPE.D3D_DRIVER_TYPE_HARDWARE, &created, &immediate);
        // Without a usable graphics card, as in some virtual machines: the processor draws.
        if (result.Failed) result = CreateDevice(D3D_DRIVER_TYPE.D3D_DRIVER_TYPE_WARP, &created, &immediate);
        result.ThrowOnFailure();
        device = created;
        context = immediate;

        // The compositor uses the device in threads of its own.
        var id = ID3D11Multithread.IID_Guid;
        ID3D11Multithread* threads;
        context->QueryInterface(&id, (void**)&threads).ThrowOnFailure();
        threads->SetMultithreadProtected(true);
        threads->Release();

        var interop = Query(compositor, CompositorInterop);
        try
        {
            void* pointer;
            // ICompositorInterop::CreateGraphicsDevice
            new HRESULT(((delegate* unmanaged<void*, void*, void**, int>)Method(interop, 3))(interop, device, &pointer)).ThrowOnFailure();
            graphics = MarshalInspectable<CompositionGraphicsDevice>.FromAbi((nint)pointer);
            Marshal.Release((nint)pointer);
        }
        finally { Marshal.Release((nint)interop); }
    }

    /// <summary>Copies the pixels to a new surface. Can be called from any thread.</summary>
    public CompositionDrawingSurface Upload(DecodedImage image)
    {
        var surface = graphics.CreateDrawingSurface(new(image.Width, image.Height),
            DirectXPixelFormat.B8G8R8A8UIntNormalized, DirectXAlphaMode.Ignore);
        var interop = Query(surface, DrawingSurfaceInterop);
        try
        {
            // The device draws on one surface at a time.
            lock (drawing)
            {
                ObjectDisposedException.ThrowIf(context == null, this);
                var id = ID3D11Texture2D.IID_Guid;
                ID3D11Texture2D* texture;
                var pixels = Stage(image);
                System.Drawing.Point offset;
                try
                {
                    // ICompositionDrawingSurfaceInterop::BeginDraw. The surface may be a part of a larger texture.
                    new HRESULT(((delegate* unmanaged<void*, RECT*, Guid*, void**, System.Drawing.Point*, int>)Method(interop, 3))
                        (interop, null, &id, (void**)&texture, &offset)).ThrowOnFailure();
                    context->CopySubresourceRegion((ID3D11Resource*)texture, 0, (uint)offset.X, (uint)offset.Y, 0, (ID3D11Resource*)pixels, 0, null);
                    texture->Release();
                    // ICompositionDrawingSurfaceInterop::EndDraw
                    new HRESULT(((delegate* unmanaged<void*, int>)Method(interop, 4))(interop)).ThrowOnFailure();
                }
                finally
                {
                    pixels->Release();
                    // Without it, the device keeps the pixels until it has something else to draw.
                    context->Flush();
                }
            }
        }
        catch
        {
            surface.Dispose();
            throw;
        }
        finally { Marshal.Release((nint)interop); }
        return surface;
    }

    /// <summary>
    /// The pixels in a texture of our own, on the way to the surface. With UpdateSubresource, which does this by itself, the copy
    /// of each page was never freed: 18 MB for each page read.
    /// </summary>
    private ID3D11Texture2D* Stage(DecodedImage image)
    {
        D3D11_TEXTURE2D_DESC description = new()
        {
            Width = (uint)image.Width, Height = (uint)image.Height, MipLevels = 1, ArraySize = 1, SampleDesc = new() { Count = 1 },
            Format = DXGI_FORMAT.DXGI_FORMAT_B8G8R8A8_UNORM, Usage = D3D11_USAGE.D3D11_USAGE_STAGING,
            CPUAccessFlags = D3D11_CPU_ACCESS_FLAG.D3D11_CPU_ACCESS_WRITE,
        };
        ID3D11Texture2D* texture;
        device->CreateTexture2D(&description, null, &texture);
        try
        {
            D3D11_MAPPED_SUBRESOURCE rows;
            context->Map((ID3D11Resource*)texture, 0, D3D11_MAP.D3D11_MAP_WRITE, 0, &rows);
            for (var y = 0; y < image.Height; y++)
                image.Pixels.Slice(y * image.Stride, image.Stride).CopyTo(new((byte*)rows.pData + y * rows.RowPitch, image.Stride));
            context->Unmap((ID3D11Resource*)texture, 0);
        }
        catch
        {
            texture->Release();
            throw;
        }
        return texture;
    }

    /// <summary>What shows a surface, stretched to the size of the visual.</summary>
    public SpriteVisual Show(CompositionDrawingSurface surface)
    {
        var brush = compositor.CreateSurfaceBrush(surface);
        brush.Stretch = CompositionStretch.Fill;
        brush.BitmapInterpolationMode = CompositionBitmapInterpolationMode.MagLinearMinLinearMipLinear;
        var visual = compositor.CreateSpriteVisual();
        visual.Brush = brush;
        return visual;
    }

    public void Dispose()
    {
        lock (drawing)
        {
            if (context == null) return;
            graphics.Dispose();
            context->Release();
            device->Release();
            device = null;
            context = null;
        }
    }

    private static HRESULT CreateDevice(D3D_DRIVER_TYPE type, ID3D11Device** device, ID3D11DeviceContext** context) =>
        PInvoke.D3D11CreateDevice(null, type, HMODULE.Null, D3D11_CREATE_DEVICE_FLAG.D3D11_CREATE_DEVICE_BGRA_SUPPORT, null, 0,
            PInvoke.D3D11_SDK_VERSION, device, null, context);

    private static void* Query(object winRT, Guid id)
    {
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(((IWinRTObject)winRT).NativeObject.ThisPtr, in id, out var pointer));
        return (void*)pointer;
    }

    private static void* Method(void* instance, int index) => (*(void***)instance)[index];
}
