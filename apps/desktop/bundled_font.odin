package main

import "core:os"
import "core:path/filepath"
import "core:strings"

// Awen's UI font is Inter 4.1 (SIL OFL 1.1, see fonts/OFL.txt) on every platform,
// so the app looks the same on Linux, macOS and Windows and matches the web client.
//
// The static TTFs are compiled into the binary and written once to the user's cache
// directory, because Dagda loads fonts by path. Dagda finds the Bold, Italic and
// BoldItalic faces itself from the "-Regular.ttf" name (font_load_styled_siblings).
// A DAGDA_FONT set by the user still wins.

BUNDLED_FONT_DIR_NAME :: "inter-4.1"

Bundled_Font_File :: struct {
	name: string,
	data: []u8,
}

BUNDLED_FONT_FILES := [?]Bundled_Font_File{
	{"Inter-Regular.ttf",    #load("fonts/Inter-Regular.ttf")},
	{"Inter-Bold.ttf",       #load("fonts/Inter-Bold.ttf")},
	{"Inter-Italic.ttf",     #load("fonts/Inter-Italic.ttf")},
	{"Inter-BoldItalic.ttf", #load("fonts/Inter-BoldItalic.ttf")},
}

bundled_font_cache_dir :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Darwin {
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, "Library", "Caches", "Awen", "fonts", BUNDLED_FONT_DIR_NAME}, allocator)
			return p
		}
	} else when ODIN_OS == .Windows {
		if local, ok := os.lookup_env("LOCALAPPDATA", context.temp_allocator); ok && local != "" {
			p, _ := filepath.join({local, "Awen", "fonts", BUNDLED_FONT_DIR_NAME}, allocator)
			return p
		}
	} else {
		if xdg, ok := os.lookup_env("XDG_CACHE_HOME", context.temp_allocator); ok && xdg != "" {
			p, _ := filepath.join({xdg, "awen", "fonts", BUNDLED_FONT_DIR_NAME}, allocator)
			return p
		}
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, ".cache", "awen", "fonts", BUNDLED_FONT_DIR_NAME}, allocator)
			return p
		}
	}
	return ""
}

// install_bundled_fonts writes the embedded Inter faces into dir (skipping files that
// are already there at the right size) and returns the path of Inter-Regular.ttf,
// or "" if any face could not be written.
install_bundled_fonts :: proc(dir: string, allocator := context.temp_allocator) -> string {
	if dir == "" {
		return ""
	}
	_ = os.make_directory_all(dir)
	regular := ""
	for f in BUNDLED_FONT_FILES {
		path, _ := filepath.join({dir, f.name}, allocator)
		if existing, err := os.read_entire_file(path, context.temp_allocator); err != nil || len(existing) != len(f.data) {
			// Write beside the target and rename, so a crash never leaves a truncated font behind.
			tmp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
			if os.write_entire_file(tmp_path, f.data) != nil {
				return ""
			}
			if os.rename(tmp_path, path) != nil {
				_ = os.remove(tmp_path)
				return ""
			}
		}
		if f.name == "Inter-Regular.ttf" {
			regular = path
		}
	}
	return regular
}

// configure_ui_font points Dagda at the bundled Inter unless DAGDA_FONT is already set.
// If the cache directory cannot be written, Linux falls back to an installed hinted
// font with separate Bold faces; macOS and Windows fall back to Dagda's system font.
configure_ui_font :: proc() {
	if existing, ok := os.lookup_env("DAGDA_FONT", context.temp_allocator); ok && len(existing) > 0 {
		return
	}
	if regular := install_bundled_fonts(bundled_font_cache_dir()); regular != "" {
		_ = os.set_env("DAGDA_FONT", regular)
		return
	}
	configure_modern_linux_font()
}
