using System.ComponentModel;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.System.Threading;

namespace Traco;

/// <summary>What a program starts with besides its arguments. The values must stay where they are until it has started.</summary>
internal sealed unsafe class ProcessAttributes : IDisposable
{
    public ProcessAttributes(uint count)
    {
        nuint size = 0;
        PInvoke.InitializeProcThreadAttributeList(default, count, 0, &size);
        List = (LPPROC_THREAD_ATTRIBUTE_LIST)NativeMemory.Alloc(size);
        if (PInvoke.InitializeProcThreadAttributeList(List, count, 0, &size)) return;
        var error = new Win32Exception();
        NativeMemory.Free(List);
        throw error;
    }

    public LPPROC_THREAD_ATTRIBUTE_LIST List { get; }

    public void Add(uint attribute, void* value, nuint size)
    {
        if (!PInvoke.UpdateProcThreadAttribute(List, 0, attribute, value, size, null, (nuint*)null)) throw new Win32Exception();
    }

    public void Dispose()
    {
        PInvoke.DeleteProcThreadAttributeList(List);
        NativeMemory.Free(List);
    }
}
