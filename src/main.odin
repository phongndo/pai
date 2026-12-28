#+feature dynamic-literals
package pai

import "core:fmt"
import "core:os"

VERSION :: "0.1.0"

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "--version" {
		fmt.println(encode(Row{"version" = VERSION}))
		return
	}
	fmt.eprintln("usage: pai --version")
	os.exit(2)
}
