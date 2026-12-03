package main

import (
	"context"
	"log"
	"os"
	"os/signal"
	"syscall"

	"rootless-overlay/internal/driver"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := driver.Run(ctx); err != nil {
		log.Fatal(err)
	}
}
