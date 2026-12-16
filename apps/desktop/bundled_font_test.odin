package main

import "core:os"
import "core:path/filepath"
import "core:testing"

@(test)
test_bundled_fonts_install_and_reuse :: proc(t: ^testing.T) {
	dir, terr := os.make_directory_temp("", "awen-bundled-fonts-*", context.temp_allocator)
	testing.expect(t, terr == nil, "temp dir")
	defer os.remove_all(dir)

	regular := install_bundled_fonts(dir)
	testing.expect(t, regular != "", "install_bundled_fonts should return the Regular face path")
	testing.expect(t, filepath.base(regular) == "Inter-Regular.ttf")

	for f in BUNDLED_FONT_FILES {
		testing.expect(t, len(f.data) > 100_000, "embedded font should be a real TTF")
		path, _ := filepath.join({dir, f.name}, context.temp_allocator)
		data, err := os.read_entire_file(path, context.temp_allocator)
		testing.expect(t, err == nil && len(data) == len(f.data), "each face should be written in full")
	}

	// A truncated file left from an earlier run is replaced.
	broken, _ := filepath.join({dir, "Inter-Bold.ttf"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(broken, []u8{1, 2, 3}) == nil)
	testing.expect(t, install_bundled_fonts(dir) == regular)
	data, _ := os.read_entire_file(broken, context.temp_allocator)
	testing.expect(t, len(data) == len(BUNDLED_FONT_FILES[1].data))
}
