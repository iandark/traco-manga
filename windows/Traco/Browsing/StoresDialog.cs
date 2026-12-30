using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The repositories where the extensions come from.</summary>
internal sealed partial class StoresDialog : Sheet
{
    private readonly ExtensionsModel extensions;
    private readonly PreferenceGroup list = new();

    public StoresDialog(ExtensionsModel extensions) : base(Strings.Get("Repositories"), 460)
    {
        this.extensions = extensions;
        var entry = new EntryRow(Strings.Get("RepositoryAddress"));
        entry.Applied += async address =>
        {
            if (await Do(() => extensions.AddStore(address))) entry.Clear();
            Update();
        };
        foreach (var part in (UIElement[])[list, new PreferenceGroup { Rows = { entry } }, Help(Strings.Get("RepositoryHelp"))]) Body.Children.Add(part);
        Update();
    }

    private void Update()
    {
        list.Rows.Clear();
        list.Visibility = extensions.Stores.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var store in extensions.Stores) list.Rows.Add(Create(store));
        list.Update();
    }

    private PreferenceRow Create(ExtensionStore store)
    {
        var name = string.IsNullOrWhiteSpace(store.Name) ? Strings.Get("Repository") : store.Name;
        var remove = new Button { Style = (Style)Application.Current.Resources["FlatIconButton"], Content = new FontIcon { Glyph = "\uE74D", FontSize = 15 } };
        AutomationProperties.SetName(remove, $"{Strings.Get("Remove")}, {name}");
        ToolTipService.SetToolTip(remove, Strings.Get("Remove"));
        remove.Click += async (_, _) =>
        {
            await Do(() => extensions.RemoveStore(store.IndexUrl));
            Update();
        };
        return new() { Title = name, Subtitle = store.IndexUrl, Children = { remove } };
    }
}
