//! Which files are pages, and in what order: the rules of `linux/src/book.rs` of the Linux app.
use std::cmp::Ordering;

const IMAGE_EXTENSIONS: &[&str] = &["jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff"];

pub fn is_page(path: &str) -> bool {
    let name = path.rsplit(['/', '\\']).next().unwrap_or_default();
    let extension = name.rsplit_once('.').map(|(_, extension)| extension.to_lowercase());
    extension.is_some_and(|e| IMAGE_EXTENSIONS.contains(&e.as_str())) && !is_hidden(path)
}

/// Common junk in archives: macOS metadata and hidden files.
fn is_hidden(path: &str) -> bool {
    // "." and ".." are just path (entries like "./p1.jpg" are common in TAR and 7z).
    path.split(['/', '\\'])
        .any(|c| (c.starts_with('.') && c != "." && c != "..") || c == "__MACOSX")
}

/// Natural order ("2.jpg" before "10.jpg"), case-insensitive.
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    let (mut a, mut b) = (a, b);
    loop {
        match (a.chars().next(), b.chars().next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let (first, second) = (take_number(&mut a), take_number(&mut b));
                let order = first.len().cmp(&second.len()).then_with(|| first.cmp(second));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(x), Some(y)) => {
                let order = x.to_lowercase().cmp(y.to_lowercase());
                if order != Ordering::Equal {
                    return order;
                }
                a = &a[x.len_utf8()..];
                b = &b[y.len_utf8()..];
            }
        }
    }
}

/// Takes the digits at the start, and returns them without the zeros on the left.
fn take_number<'a>(text: &mut &'a str) -> &'a str {
    let end = text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len());
    let (digits, rest) = text.split_at(end);
    *text = rest;
    digits.trim_start_matches('0')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_sort_by_value() {
        let mut names = vec!["c 10/1.png", "c 3/10.PNG", "C 3/2.png", "c 3/002b.png", "c 3/2a.png"];
        names.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(names, ["C 3/2.png", "c 3/2a.png", "c 3/002b.png", "c 3/10.PNG", "c 10/1.png"]);
        assert_eq!(natural_cmp("É1", "é01"), Ordering::Equal);
    }

    #[test]
    fn only_visible_images_are_pages() {
        for name in ["1.jpg", "./a/1.WEBP", "../x.tiff", "a\\b.png"] {
            assert!(is_page(name), "{name}");
        }
        for name in ["1.txt", "png", "__MACOSX/._1.png", "a/.hidden.png", ".x/1.png", "dir.png/readme"] {
            assert!(!is_page(name), "{name}");
        }
    }
}
