// Package conf used to configuration vars on runtime
package conf

import "github.com/natholdallas/natools4go/vipers"

var (
	Flag *FlagConf = new(FlagConf)
	App  *AppConf  = new(AppConf)
)

// Load parses CLI flags and reads conf.toml. It must run once from the process
// entrypoint before Validate or any package reads Flag/App.
func Load() {
	LoadFlag()
	LoadApp()
}

// Validate panics with every invalid key. The `cfg` tag makes a failure name the
// conf.toml key the operator has to edit instead of the Go field.
func Validate() {
	vipers.MustValidate(Flag)
	vipers.MustValidate(App, "cfg")
}
