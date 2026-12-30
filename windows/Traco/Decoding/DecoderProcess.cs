using System.ComponentModel;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.System.JobObjects;
using Windows.Win32.System.Threading;

namespace Traco.Decoding;

/// <summary>
/// One run of the decoder, which opens the files that come from outside. It is in an AppContainer that
/// may only read the files of installed packages, itself among them: it can neither open files of the user nor use the network, and in a job that limits its
/// memory, does not let it start programs, and ends it with the app, however the app ends.
/// </summary>
internal sealed unsafe class DecoderProcess : IDisposable
{
    /// <summary>Well above what a real page needs: a 600 dpi A4 scan is about 100 MiB decoded.</summary>
    private const nuint MemoryLimit = 1 << 30;
    private const string ContainerName = "Traco.Decoder";
    private const int ExitUnprotected = 3;
    private static readonly HRESULT AlreadyExists = PInvoke.HRESULT_FROM_WIN32(WIN32_ERROR.ERROR_ALREADY_EXISTS);

    /// <summary>Made once: it is the same for every run.</summary>
    private static readonly Lazy<nint> Container = new(() => (nint)ContainerSid().Value);
    private static readonly Lazy<nint> PackageContents = new(() => (nint)CapabilitySid("packageContents").Value);

    private readonly SafeFileHandle job;
    private readonly SafeFileHandle process;
    private readonly AnonymousPipeServerStream input = new(PipeDirection.Out, HandleInheritability.Inheritable);
    private readonly AnonymousPipeServerStream output = new(PipeDirection.In, HandleInheritability.Inheritable);

    public DecoderProcess(string program)
    {
        job = CreateJob();
        try
        {
            process = Start(program);
        }
        catch
        {
            job.Dispose();
            input.Dispose();
            output.Dispose();
            throw;
        }
        finally
        {
            input.DisposeLocalCopyOfClientHandle();
            output.DisposeLocalCopyOfClientHandle();
        }
        Writer = new BinaryWriter(new BufferedStream(input, 256));
        Reader = new BinaryReader(output);
    }

    public BinaryWriter Writer { get; }
    public BinaryReader Reader { get; }

    /// <summary>Opens a file for the decoder, and returns the value of the handle there.</summary>
    public ulong Give(SafeFileHandle file)
    {
        HANDLE copy;
        if (!PInvoke.DuplicateHandle(PInvoke.GetCurrentProcess(), (HANDLE)file.DangerousGetHandle(), (HANDLE)process.DangerousGetHandle(),
            &copy, 0, false, DUPLICATE_HANDLE_OPTIONS.DUPLICATE_SAME_ACCESS))
        {
            throw new DecoderException(DecoderError.Stopped);
        }
        return (ulong)copy.Value;
    }

    /// <summary>Takes a handle that the decoder left for the app, which is closed there.</summary>
    public SafeFileHandle Take(ulong handle)
    {
        HANDLE copy;
        if (!PInvoke.DuplicateHandle((HANDLE)process.DangerousGetHandle(), (HANDLE)(nint)handle, PInvoke.GetCurrentProcess(),
            &copy, 0, false, DUPLICATE_HANDLE_OPTIONS.DUPLICATE_SAME_ACCESS | DUPLICATE_HANDLE_OPTIONS.DUPLICATE_CLOSE_SOURCE))
        {
            throw new DecoderException(DecoderError.Stopped);
        }
        return new SafeFileHandle(copy, ownsHandle: true);
    }

    /// <summary>Ends it at once. Whoever waits for a reply gets an error.</summary>
    public void Kill() => PInvoke.TerminateJobObject((HANDLE)job.DangerousGetHandle(), 9);

    /// <summary>Why it stopped answering.</summary>
    public DecoderException ExitReason()
    {
        uint code = 0;
        PInvoke.WaitForSingleObject((HANDLE)process.DangerousGetHandle(), 1000);
        PInvoke.GetExitCodeProcess((HANDLE)process.DangerousGetHandle(), &code);
        return new(code == ExitUnprotected ? DecoderError.Unprotected : DecoderError.Stopped, $"exit code 0x{code:X}");
    }

    public void Dispose()
    {
        // The last handle of the job ends the process.
        job.Dispose();
        process.Dispose();
        input.Dispose();
        output.Dispose();
    }

    private static SafeFileHandle CreateJob()
    {
        var job = new SafeFileHandle(PInvoke.CreateJobObject(null, default(PCWSTR)), ownsHandle: true);
        if (job.IsInvalid) throw new Win32Exception();
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = default;
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT.JOB_OBJECT_LIMIT_PROCESS_MEMORY
            | JOB_OBJECT_LIMIT.JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            | JOB_OBJECT_LIMIT.JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        limits.BasicLimitInformation.ActiveProcessLimit = 1;
        limits.ProcessMemoryLimit = MemoryLimit;
        // No clipboard, desktop or global atoms: nothing of what the user has on the screen.
        JOBOBJECT_BASIC_UI_RESTRICTIONS windows = new() { UIRestrictionsClass = (JOB_OBJECT_UILIMIT)0xFF };
        var handle = (HANDLE)job.DangerousGetHandle();
        if (!PInvoke.SetInformationJobObject(handle, JOBOBJECTINFOCLASS.JobObjectExtendedLimitInformation, &limits, (uint)sizeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION))
            || !PInvoke.SetInformationJobObject(handle, JOBOBJECTINFOCLASS.JobObjectBasicUIRestrictions, &windows, (uint)sizeof(JOBOBJECT_BASIC_UI_RESTRICTIONS)))
        {
            var error = new Win32Exception();
            job.Dispose();
            throw error;
        }
        return job;
    }

    private SafeFileHandle Start(string program)
    {
        nuint size = 0;
        PInvoke.InitializeProcThreadAttributeList(default, 4, 0, &size);
        var attributes = (LPPROC_THREAD_ATTRIBUTE_LIST)NativeMemory.Alloc(size);
        try
        {
            if (!PInvoke.InitializeProcThreadAttributeList(attributes, 4, 0, &size)) throw new Win32Exception();
            try
            {
                // Without it, the decoder could not even start from the folder of an installed package.
                SID_AND_ATTRIBUTES capability = new() { Sid = new((void*)PackageContents.Value), Attributes = PInvoke.SE_GROUP_ENABLED };
                SECURITY_CAPABILITIES capabilities = new() { AppContainerSid = new((void*)Container.Value), Capabilities = &capability, CapabilityCount = 1 };
                Add(attributes, PInvoke.PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, &capabilities, (nuint)sizeof(SECURITY_CAPABILITIES));
                // Only these reach the decoder, whatever other handles the app has open.
                var handles = stackalloc HANDLE[2] { (HANDLE)input.ClientSafePipeHandle.DangerousGetHandle(), (HANDLE)output.ClientSafePipeHandle.DangerousGetHandle() };
                Add(attributes, PInvoke.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles, (nuint)(2 * sizeof(HANDLE)));
                // In the job from its first instruction.
                var jobs = (HANDLE)job.DangerousGetHandle();
                Add(attributes, PInvoke.PROC_THREAD_ATTRIBUTE_JOB_LIST, &jobs, (nuint)sizeof(HANDLE));
                var children = PInvoke.PROCESS_CREATION_CHILD_PROCESS_RESTRICTED;
                Add(attributes, PInvoke.PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY, &children, sizeof(uint));

                STARTUPINFOEXW startup = default;
                startup.StartupInfo.cb = (uint)sizeof(STARTUPINFOEXW);
                startup.StartupInfo.dwFlags = STARTUPINFOW_FLAGS.STARTF_USESTDHANDLES;
                startup.StartupInfo.hStdInput = handles[0];
                startup.StartupInfo.hStdOutput = handles[1];
                startup.lpAttributeList = attributes;
                PROCESS_INFORMATION information;
                // Without a console, whose window host would be a process started by the decoder.
                fixed (char* path = program)
                {
                    if (!PInvoke.CreateProcess(path, default, null, null, true,
                        PROCESS_CREATION_FLAGS.EXTENDED_STARTUPINFO_PRESENT | PROCESS_CREATION_FLAGS.DETACHED_PROCESS,
                        null, default, &startup.StartupInfo, &information))
                    {
                        throw new Win32Exception();
                    }
                }
                new SafeFileHandle(information.hThread, ownsHandle: true).Dispose();
                return new SafeFileHandle(information.hProcess, ownsHandle: true);
            }
            finally
            {
                PInvoke.DeleteProcThreadAttributeList(attributes);
            }
        }
        finally
        {
            NativeMemory.Free(attributes);
        }
    }

    private static void Add(LPPROC_THREAD_ATTRIBUTE_LIST list, uint attribute, void* value, nuint size)
    {
        if (!PInvoke.UpdateProcThreadAttribute(list, 0, attribute, value, size, null, (nuint*)null)) throw new Win32Exception();
    }

    private static PSID CapabilitySid(string name)
    {
        PSID* groups, sids;
        uint groupCount, count;
        fixed (char* text = name)
        {
            // Kept for as long as the app runs, as the one of the container.
            if (!PInvoke.DeriveCapabilitySidsFromName(text, &groups, &groupCount, &sids, &count)) throw new Win32Exception();
        }
        return sids[0];
    }

    /// <summary>
    /// The identity of the container. Windows only starts programs in one that has a profile, which stays registered
    /// for the user; the decoder keeps nothing in it.
    /// </summary>
    private static PSID ContainerSid()
    {
        PSID sid;
        fixed (char* name = ContainerName)
        {
            var result = PInvoke.CreateAppContainerProfile(name, name, name, null, 0, &sid);
            if (result == AlreadyExists) result = PInvoke.DeriveAppContainerSidFromAppContainerName(name, &sid);
            result.ThrowOnFailure();
        }
        return sid;
    }
}
