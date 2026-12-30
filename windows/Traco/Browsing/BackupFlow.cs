using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>Creates and restores backups, with what is asked and told on the way.</summary>
internal sealed class BackupFlow(RestoreModel restore, Func<Api?> server, IShell shell, Func<WindowId> window)
{
    private Api Server => server() ?? throw new ServerException(ServerError.NotAnswering);

    public async Task Create()
    {
        var picker = new FileSavePicker(window()) { SuggestedFileName = $"traco_{DateTime.Now:yyyy-MM-dd}", DefaultFileExtension = ".tachibk" };
        picker.FileTypeChoices.Add(Strings.Get("Backup"), [".tachibk"]);
        if (await picker.PickSaveFileAsync() is not { } chosen) return;
        shell.Notice(Strings.Get("CreatingBackup"));
        // Through another file: one that stops in the middle does not take the place of an older backup.
        var temporary = chosen.Path + ".new";
        try
        {
            long size;
            await using (var file = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None)) size = await Server.CreateBackup(file);
            File.Move(temporary, chosen.Path, overwrite: true);
            shell.Notice(Strings.Format("BackupSaved", size / 1024));
        }
        catch (Exception e) when (e is ServerException or IOException or UnauthorizedAccessException)
        {
            TryDelete(temporary);
            shell.Notice(Strings.Format("ErrorWith", e is ServerException ? Strings.Reason(e) : Strings.Get("ErrorCannotWrite")));
        }
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); }
        // The failure that is told is the one before.
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>Returns whether something was restored.</summary>
    public async Task<bool> Restore()
    {
        try
        {
            switch (await restore.Previous())
            {
                case PreviousRestore.Running: return await Follow(restore.Follow);
                case PreviousRestore.Unknown when !await Ask(Strings.Get("RestoreUnknown"), Strings.Get("RestoreAnyway")): return false;
            }
            var picker = new FileOpenPicker(window()) { FileTypeFilter = { ".tachibk", ".gz" } };
            if (await picker.PickSingleFileAsync() is not { } chosen) return false;
            var name = Path.GetFileName(chosen.Path);
            var file = await Task.Run(() => File.ReadAllBytes(chosen.Path));
            var check = await Server.CheckBackup(name, file);
            List<string> text = [Strings.Format("ConfirmRestore", name)];
            if (check.MissingSources.Length > 0) text.Add(Strings.Format("MissingSources", Names(check.MissingSources)));
            if (check.MissingTrackers.Length > 0) text.Add(Strings.Format("MissingTrackers", Names(check.MissingTrackers)));
            return await Ask(string.Join("\n\n", text), Strings.Get("Restore")) && await Follow(() => restore.Restore(name, file));
        }
        catch (Exception e) when (e is ServerException or IOException or UnauthorizedAccessException)
        {
            shell.Notice(Strings.Format("ErrorWith", Strings.Reason(e)));
            return false;
        }

        static string Names(Named[] items) => string.Join(", ", items.Select(item => item.Name));
    }

    private async Task<bool> Ask(string text, string answer) => await shell.Show(new Question(Strings.Get("RestoreBackup"), text, answer)) == ContentDialogResult.Primary;

    /// <summary>It goes on when its dialog is closed, and the end is told in a notice.</summary>
    private async Task<bool> Follow(Func<Task<int>> work)
    {
        var dialog = new RestoreDialog(restore);
        _ = shell.Show(dialog);
        try
        {
            var added = await work();
            shell.Notice(added == 0 ? Strings.Get("RestoredNone") : Strings.Count("Restored", added));
            return true;
        }
        catch (ServerException e)
        {
            shell.Notice(Strings.Format(restore.IsLost ? "RestoreLost" : "ErrorWith", Strings.Reason(e)));
            return false;
        }
        finally { dialog.Hide(); }
    }
}

/// <summary>How far a restore is.</summary>
internal sealed partial class RestoreDialog : Sheet
{
    private readonly RestoreModel restore;
    private readonly TextBlock step = Text(Strings.Get("Uploading"));
    private readonly ProgressBar bar = new() { Maximum = 1, IsIndeterminate = true };

    public RestoreDialog(RestoreModel restore) : base(Strings.Get("RestoringBackup"), 360)
    {
        this.restore = restore;
        CloseButtonText = Strings.Get("InBackground");
        Body.Children.Add(step);
        Body.Children.Add(bar);
        restore.Advanced += Update;
        Closed += (_, _) =>
        {
            restore.Advanced -= Update;
            bar.IsIndeterminate = false;
        };
    }

    private void Update()
    {
        bar.IsIndeterminate = restore.Status is not { TotalManga: > 0 };
        if (restore.Status is not { } status)
        {
            step.Text = Strings.Get("RestorePreparing");
            return;
        }
        var what = status.State.Replace("RESTORING_", "") is "CATEGORIES" or "MANGA" or "META" or "SETTINGS" ? Strings.Get(status.State.Replace("RESTORING_", "Restore")) : Strings.Get("RestorePreparing");
        step.Text = status.TotalManga > 0 ? $"{what} · {Strings.Format("AOfB", status.MangaProgress, status.TotalManga)}" : what;
        if (status.TotalManga > 0) bar.Value = (double)status.MangaProgress / status.TotalManga;
    }
}
