// Package main is the entry point of webgx.
package main

import "webgx/internal/app"

// @title						webgx
// @version					1.0
// @description				webgx backend API for the user app, admin console, and shared config/rate endpoints.
// @securityDefinitions.apikey	ApiKeyAuth
// @in							header
// @name						Authorization
func main() {
	app.Run()
}
