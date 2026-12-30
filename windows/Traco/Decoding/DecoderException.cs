namespace Traco.Decoding;

/// <summary>Why a file or a page was not decoded. The first ones are the codes of the decoder.</summary>
public enum DecoderError : byte
{
    Damaged = 1,
    Password = 2,
    /// <summary>The document has no page with that number, or the page has no size.</summary>
    NoPage = 3,
    /// <summary>The archive has no images.</summary>
    Empty = 4,
    UnrecognizedFormat = 5,
    TooManyImages = 6,
    TooManyEntries = 7,
    TooLargeExtracted = 8,
    /// <summary>The file is larger, or has more pages, than can be opened.</summary>
    TooBig = 9,
    CannotWrite = 10,
    /// <summary>The page needs more memory than is allowed.</summary>
    TooLarge = 11,

    /// <summary>The decoder ended in the middle of the request, most likely for lack of memory.</summary>
    Stopped = 100,
    TooSlow,
    /// <summary>The decoder was started without its restrictions, so it decodes nothing.</summary>
    Unprotected,
}

public sealed class DecoderException(DecoderError error, string? details = null)
    : Exception(details is null ? error.ToString() : $"{error} ({details})")
{
    public DecoderError Error { get; } = error;
}
