package pai

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// The package links the archive directly. A plain Odin build uses system SQLite.
when #config(STATIC_SQLITE, false) {
	when ODIN_OS == .Darwin {
		foreign import sqlite "system:System"
	} else {
		foreign import sqlite "system:c"
	}
} else {
	foreign import sqlite "system:sqlite3"
}

foreign sqlite {
	sqlite3_open :: proc(name: cstring, db: ^rawptr) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: c.int, stmt: ^rawptr, tail: rawptr) -> c.int ---
	sqlite3_bind_text :: proc(stmt: rawptr, i: c.int, s: cstring, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_count :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_name :: proc(stmt: rawptr, i: c.int) -> cstring ---
	sqlite3_column_text :: proc(stmt: rawptr, i: c.int) -> cstring ---
	sqlite3_column_bytes :: proc(stmt: rawptr, i: c.int) -> c.int ---
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	sqlite3_errmsg :: proc(db: rawptr) -> cstring ---
}

db: rawptr
Row :: map[string]string
cs :: strings.clone_to_cstring

// Stop on storage failure. Never issue a prompt if its dispatch cannot be committed.
check_db :: proc(rc: c.int) {
	if rc != 0 {
		fmt.eprintln("sqlite", sqlite3_errmsg(db))
		os.exit(1)
	}
}

query :: proc(sql: cstring, args: ..string) -> (rows: [dynamic]Row) {
	stmt: rawptr
	check_db(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
	defer sqlite3_finalize(stmt)
	for s, i in args {
		check_db(sqlite3_bind_text(stmt, c.int(i + 1), cs(s), c.int(len(s)), nil))
	}
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {check_db(rc)}
		r := make(Row)
		for j: c.int = 0; j < sqlite3_column_count(stmt); j += 1 {
			key := strings.clone(string(sqlite3_column_name(stmt, j)))
			ptr := sqlite3_column_text(stmt, j)
			n := int(sqlite3_column_bytes(stmt, j))
			r[key] = strings.clone(string(([^]byte)(ptr)[:n]))
		}
		append(&rows, r)
	}
	return
}

one :: proc(sql: cstring, args: ..string) -> Row {
	rows := query(sql, ..args)
	if len(rows) == 0 {return nil}
	return rows[0]
}

encode :: proc(value: any) -> string {
	b, err := json.marshal(value)
	assert(err == nil)
	return string(b)
}

decode :: proc(s: string) -> json.Value {
	v, err := json.parse(s, .JSON, true)
	if err != nil {return nil}
	return v
}
