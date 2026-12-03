// Package main is the entry point of webgx.
package main

import (
	"context"
	"os"
	"os/signal"
	"syscall"

	"webgx/internal/auth"
	"webgx/internal/conf"
	"webgx/internal/db"
	"webgx/internal/flag"
	"webgx/internal/srv"
	"webgx/internal/task"
)

// @title						webgx
// @version					1.0
// @description				webgx backend API for the user app, admin console, and shared config/rate endpoints.
// @securityDefinitions.apikey	ApiKeyAuth
// @in							header
// @name						Authorization
func main() {
	// One-shot flags (--gensec, --db-*, --adm, ...) exit inside the flag
	// helpers; only a normal boot reaches the HTTP server.
	conf.Load()
	flag.PreRun()
	conf.Validate()
	auth.Setup()
	db.Connect()
	defer db.Close()
	flag.Run()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	schedule := task.Start()
	defer func() { <-schedule.Stop().Done() }()

	if err := srv.Run(ctx); err != nil {
		panic(err)
	}
}
