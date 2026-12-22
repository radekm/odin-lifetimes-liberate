package liberate

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

// Diagnostics for files in `tests/cases` must be exactly on lines marked by `// ERROR` and `// UNVERIFIED`.
@(test)
test_cases :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	directory := #directory + "/../tests/cases"
	entries, err := os.read_all_directory_by_path(directory, context.allocator)
	testing.expect(t, err == nil && len(entries) > 0, "no test cases found")

	for entry in entries {
		if filepath.ext(entry.name) != ".odin" {
			continue
		}
		diagnostics, ok := check(entry.fullpath, {#directory + "/../tests/cases/annotations.txt"}, {})
		if !testing.expectf(t, ok, "%s: check did not run", entry.name) {
			continue
		}
		src, read_err := os.read_entire_file(entry.fullpath, context.allocator)
		testing.expect(t, read_err == nil)

		for line, i in strings.split_lines(string(src)) {
			markers := [Diagnostic_Kind]string{.Error = "// ERROR", .Unverified = "// UNVERIFIED"}
			for marker, kind in markers {
				text := ""
				for d in diagnostics {
					if d.kind == kind && d.pos.line == i + 1 {
						text = d.text
					}
				}
				expected := strings.contains(line, marker)
				testing.expectf(t, expected == (text != ""), "%s(%d): expected %v: %v, got: %q",
				                entry.name, i + 1, kind, expected, text)
			}
		}
	}
}
