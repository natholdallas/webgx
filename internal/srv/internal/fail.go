package internal

import (
	"github.com/gofiber/fiber/v3"
	"github.com/natholdallas/natools4go/fext"
	"github.com/natholdallas/natools4go/flow"
)

// The helpers below turn the recurring handler failure shapes into a panic, so a
// handler body stays a straight line instead of repeating
// "if err != nil { return &fext.Fail{...} }".
//
// A panic is only safe because fext.Recover is registered on every API group
// after its logger (see srv.newApp): it converts the panic back into the
// returned error, the access-log line is still emitted, and fext.ErrorHandler
// renders the same envelope the return statement used to.

// MustFail returns v when err is nil and panics with f(err) otherwise.
func MustFail[T any](v T, err error, f func(error) *fext.Fail) T {
	return flow.MustMap(v, err, func(err error) error { return f(err) })
}

// MustData maps a bind/parse failure to 400 InvalidData, echoing the cause.
func MustData[T any](v T, err error) T {
	return MustFail(v, err, func(err error) *fext.Fail {
		return &fext.Fail{Code: InvalidData, Message: err.Error()}
	})
}

// MustFound maps a missing row to 404 RecordNotFound, dropping the cause.
func MustFound[T any](v T, err error) T {
	return MustFail(v, err, func(error) *fext.Fail {
		return &fext.Fail{Code: RecordNotFound, Status: fiber.StatusNotFound}
	})
}

// MustCode wraps a write failure as {Code: code, System: err}.
func MustCode(err error, code string) {
	MustFail(struct{}{}, err, func(err error) *fext.Fail {
		return &fext.Fail{Code: code, System: err}
	})
}

// MustOauth maps a third-party verification failure to 400 OauthFailed.
func MustOauth(err error) {
	MustFail(struct{}{}, err, func(err error) *fext.Fail {
		return &fext.Fail{Code: OauthFailed, Status: fiber.StatusBadRequest, System: err}
	})
}

// Must500 returns v when err is nil and panics with {Status: 500, System: err}
// otherwise. It is the value form because every unclassified fault in the
// handlers still needs the value it was computing.
func Must500[T any](v T, err error) T {
	return MustFail(v, err, func(err error) *fext.Fail {
		return &fext.Fail{Status: fiber.StatusInternalServerError, System: err}
	})
}

// Reject panics with f when cond is true. It replaces
// "if cond { return &fext.Fail{...} }".
func Reject(cond bool, f *fext.Fail) {
	flow.MustIf(cond, f)
}
