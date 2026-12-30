namespace Traco.Reading;

/// <summary>Which files of a folder are pages, and in what order: the rules of Decoder/src/names.rs.</summary>
public static class PageNames
{
    public static readonly string[] ImageExtensions = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".tif", ".tiff"];

    public static bool IsImage(string path) => ImageExtensions.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase);

    /// <summary>Not the hidden files, such as the metadata of macOS.</summary>
    public static bool IsPage(string name) => IsImage(name) && !name.StartsWith('.');

    /// <summary>Natural order ("2.jpg" before "10.jpg"), without telling apart upper and lower case.</summary>
    public static int Compare(string a, string b)
    {
        int i = 0, j = 0;
        while (i < a.Length && j < b.Length)
        {
            int order;
            if (char.IsAsciiDigit(a[i]) && char.IsAsciiDigit(b[j]))
            {
                ReadOnlySpan<char> first = TakeNumber(a, ref i), second = TakeNumber(b, ref j);
                order = first.Length != second.Length ? first.Length - second.Length : first.SequenceCompareTo(second);
            }
            else order = char.ToLowerInvariant(a[i++]) - char.ToLowerInvariant(b[j++]);
            if (order != 0) return order;
        }
        return (a.Length - i) - (b.Length - j);
    }

    /// <summary>The digits from there on, without the zeros on the left.</summary>
    private static ReadOnlySpan<char> TakeNumber(string text, ref int index)
    {
        var start = index;
        while (index < text.Length && char.IsAsciiDigit(text[index])) index++;
        return text.AsSpan(start, index - start).TrimStart('0');
    }
}
