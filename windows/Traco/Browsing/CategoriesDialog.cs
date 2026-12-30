using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;

namespace Traco.Browsing;

/// <summary>Creates, names, moves and deletes categories.</summary>
internal sealed partial class CategoriesDialog : Sheet
{
    private readonly CategoriesModel model;
    private readonly PreferenceGroup list = new();

    public CategoriesDialog(CategoriesModel model) : base(Strings.Get("Categories"), 460)
    {
        this.model = model;
        var entry = new EntryRow(Strings.Get("NewCategory"));
        entry.Applied += async name =>
        {
            if (!await Do(() => model.Create(name))) return;
            entry.Clear();
        };
        foreach (var part in (UIElement[])[list, new PreferenceGroup { Rows = { entry } }, Help(Strings.Get("CategoriesHelp"))]) Body.Children.Add(part);
        model.Changed += Update;
        Closed += (_, _) => model.Changed -= Update;
        Opened += (_, _) => _ = Do(async () => { if (await model.Load() is { } failure) throw failure; });
    }

    private void Update()
    {
        list.Rows.Clear();
        list.Visibility = model.Categories.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var category in model.Categories)
        {
            var row = new EntryRow(Strings.Get("Name"), category.Name);
            row.Applied += name => _ = Do(() => model.Rename(category, name));
            row.AddButton("\uE70E", Strings.Get("MoveUp"), () => _ = Do(() => model.Move(category, -1)), category != model.Categories[0]);
            row.AddButton("\uE70D", Strings.Get("MoveDown"), () => _ = Do(() => model.Move(category, 1)), category != model.Categories[^1]);
            row.AddButton("\uE74D", Strings.Get("DeleteCategory"), () => _ = Do(() => model.Delete(category)));
            list.Rows.Add(row);
        }
        list.Update();
    }
}

/// <summary>Chooses the categories of a manga. Its second button asks for the dialog above.</summary>
internal sealed partial class ChooseCategoriesDialog : Sheet
{
    private readonly CategoriesModel model;
    private readonly PreferenceGroup list = new();
    private readonly TextBlock empty = Help(Strings.Get("NoCategories"));

    public ChooseCategoriesDialog(CategoriesModel model) : base(Strings.Get("MangaCategories"), 420)
    {
        this.model = model;
        SecondaryButtonText = Strings.Get("ManageCategories");
        SetMain(Strings.Get("Save"), () => Do(model.SaveChosen));
        empty.Visibility = Visibility.Collapsed;
        Body.Children.Add(list);
        Body.Children.Add(empty);
        model.Changed += Update;
        Closed += (_, _) => model.Changed -= Update;
        if (model.IsLoaded) Update();
        else Opened += (_, _) => _ = Do(async () => { if (await model.Load() is { } failure) throw failure; });
    }

    private void Update()
    {
        list.Rows.Clear();
        (list.Visibility, empty.Visibility) = model.Categories.Length > 0 ? (Visibility.Visible, Visibility.Collapsed) : (Visibility.Collapsed, Visibility.Visible);
        foreach (var category in model.Categories)
        {
            var check = new CheckBox { MinWidth = 0, MinHeight = 0, Padding = new(0), IsChecked = model.Chosen.Contains(category.Id) };
            check.Checked += (_, _) => model.Chosen.Add(category.Id);
            check.Unchecked += (_, _) => model.Chosen.Remove(category.Id);
            AutomationProperties.SetName(check, category.Name);
            var row = new PreferenceRow { Title = category.Name, Prefix = check };
            // The row does what its box does.
            row.Tapped += (_, e) =>
            {
                if (e.OriginalSource is not CheckBox) check.IsChecked = check.IsChecked != true;
                e.Handled = true;
            };
            check.Tapped += (_, e) => e.Handled = true;
            list.Rows.Add(row);
        }
        list.Update();
    }
}
