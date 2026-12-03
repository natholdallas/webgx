// Package conf used to configuration vars on runtime
package conf

import (
	"fmt"
	"strings"

	"github.com/natholdallas/natools4go/vipers"
)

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

func Validate() {
	// The `cfg` tag makes a failure name the conf.toml key the operator has to
	// edit (e.g. smtp.tls) instead of the Go field.
	vipers.MustValidate(Flag)
	vipers.MustValidate(App, "cfg")
	// Host and port are driver-specific (sqlite needs neither). A
	// `required_unless` tag takes field/value pairs only, so "required unless
	// the driver is one of two names" would need one tag per name and would
	// report the same key once per tag; keep this as one check, one message.
	validateDatabase()
	// The body limit caps the whole request, so it must fit the largest single
	// file we accept; otherwise the upload is rejected before its own check.
	if App.BodyLimit < max(App.MediaMaxSize, App.AvatarMaxSize) {
		panic(fmt.Errorf(
			"app.body-limit (%d MB) must be >= resources.media-max-size and resources.media-avatar-max-size",
			App.BodyLimit,
		))
	}
}

// validateDatabase enforces the connection fields each driver actually needs.
// A blanket `validate:"required"` on host/port/credentials made sqlite unusable:
// a file database needs none of them.
func validateDatabase() {
	switch App.DBDriver {
	case "sqlite", "sqlite3":
		return
	}
	var missing []string
	if App.DBHost == "" {
		missing = append(missing, "db.host")
	}
	if App.DBPort == "" {
		missing = append(missing, "db.port")
	}
	if len(missing) > 0 {
		panic(fmt.Errorf("missing required configuration:\n\t%s", strings.Join(missing, "\n\t")))
	}
}
