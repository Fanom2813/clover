use std::ffi::{c_char, CString};
use std::panic::{catch_unwind, UnwindSafe};

use ratex_layout::{layout, to_display_list, validate_layout, LayoutOptions};
use ratex_types::color::Color;
use ratex_types::math_style::MathStyle;

/// The display list of `latex` as JSON, or null when it cannot be read or
/// RaTeX panics. Free it with `clover_math_free`.
///
/// # Safety
/// `latex` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn clover_math_layout(latex: *const u8, len: usize) -> *mut c_char {
    if latex.is_null() {
        return std::ptr::null_mut();
    }
    let bytes = std::slice::from_raw_parts(latex, len);
    guarded(|| display_list(std::str::from_utf8(bytes).ok()?))
}

/// # Safety
/// `json` must be null or come from `clover_math_layout`, and be freed once.
#[no_mangle]
pub unsafe extern "C" fn clover_math_free(json: *mut c_char) {
    if !json.is_null() {
        drop(CString::from_raw(json));
    }
}

fn guarded(work: impl FnOnce() -> Option<String> + UnwindSafe) -> *mut c_char {
    match catch_unwind(work) {
        Ok(Some(json)) => CString::new(json).map_or(std::ptr::null_mut(), CString::into_raw),
        _ => std::ptr::null_mut(),
    }
}

fn display_list(latex: &str) -> Option<String> {
    let nodes = ratex_parser::parse(latex).ok()?;
    let options = LayoutOptions::default()
        .with_style(MathStyle::Display)
        .with_color(Color::new(0.0, 0.0, 0.0, 1.0));
    let laid_out = layout(&nodes, &options);
    validate_layout(&laid_out).ok()?;
    serde_json::to_string(&to_display_list(&laid_out)).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_panic_becomes_null() {
        assert!(guarded(|| panic!("inside the layout")).is_null());
    }

    #[test]
    fn a_fraction_is_laid_out_and_nonsense_is_not() {
        assert!(display_list(r"\frac{1}{2}").unwrap().contains("GlyphPath"));
        assert!(display_list(r"\nonsense{").is_none());
    }
}
