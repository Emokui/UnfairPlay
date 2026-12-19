package cmd

import (
	"context"
	"errors"
	"reflect"

	"github.com/majd/ipatool/v2/internal/progress"
	"github.com/majd/ipatool/v2/pkg/appstore"
	"github.com/spf13/cobra"
	"github.com/thediveo/enumflag/v2"
)

var version = "dev"
var deskSessionFD = -1

type contextKey string

const interactiveKey contextKey = "interactive"

func withProgressCounts(ctx context.Context, format OutputFormat) context.Context {
	if format != OutputFormatJSON {
		return ctx
	}
	return progress.WithCounts(ctx, func(phase, message string, completed, total int64) {
		dependencies.Logger.Log().Str("phase", phase).Int64("completed", completed).Int64("total", total).Msg(message)
	})
}

func rootCmd() *cobra.Command {
	var (
		verbose        bool
		nonInteractive bool
		format         OutputFormat
	)

	cmd := &cobra.Command{
		Use:           "ipatool",
		Short:         "A cli tool for interacting with Apple's ipa files",
		SilenceErrors: true,
		SilenceUsage:  true,
		Version:       version,
		PersistentPreRunE: func(cmd *cobra.Command, args []string) error {
			if err := validateSessionProfile(sessionProfile); err != nil {
				return err
			}
			if deskSessionFD != -1 && (deskSessionFD != 3 || sessionProfile == "") {
				return errors.New("desktop session channel requires fd 3 and a named profile")
			}
			ctx := context.WithValue(cmd.Context(), interactiveKey, !nonInteractive)
			cmd.SetContext(withProgressCounts(ctx, format))
			return initWithCommand(cmd)
		},
	}

	cmd.PersistentFlags().VarP(
		enumflag.New(&format, "format", map[OutputFormat][]string{
			OutputFormatText: {"text"},
			OutputFormatJSON: {"json"},
		}, enumflag.EnumCaseSensitive), "format", "", "sets output format for command; can be 'text', 'json'")
	cmd.PersistentFlags().BoolVar(&verbose, "verbose", false, "enables verbose logs")
	cmd.PersistentFlags().BoolVarP(&nonInteractive, "non-interactive", "", false, "run in non-interactive session")
	cmd.PersistentFlags().StringVar(&keychainPassphrase, "keychain-passphrase", "", "passphrase for unlocking keychain")
	cmd.PersistentFlags().StringVar(&sessionProfile, "profile", "", "Isolated session profile UUID (UnfairPlay Desk)")

	cmd.PersistentFlags().IntVar(&deskSessionFD, "desk-session-fd", -1, "private desktop session channel")
	_ = cmd.PersistentFlags().MarkHidden("desk-session-fd")
	// Component preloading must never initialize a session or prompt for credentials.
	cmd.AddCommand(&cobra.Command{
		Use: "prepare-components", Hidden: true, Args: cobra.NoArgs,
		PersistentPreRunE: func(cmd *cobra.Command, args []string) error {
			dependencies.Logger = newLogger(format, verbose)
			if deskSessionFD != -1 || sessionProfile != "" {
				return errors.New("component preparation does not use a session")
			}
			return nil
		},
		RunE: func(cmd *cobra.Command, args []string) error {
			return appstore.Prepare(progress.WithContext(withProgressCounts(cmd.Context(), format), newStageReporter()))
		},
	})
	cmd.AddCommand(authCmd())
	cmd.AddCommand(downloadCmd())
	cmd.AddCommand(listPurchasesCmd())
	cmd.AddCommand(purchaseCmd())
	cmd.AddCommand(searchCmd())
	cmd.AddCommand(ListVersionsCmd())
	cmd.AddCommand(getVersionMetadataCmd())
	cmd.AddCommand(mcpCmd())

	return cmd
}

// Execute runs the program and returns the appropriate exit status code.
func Execute() int {
	cmd := rootCmd()
	err := cmd.Execute()

	if err != nil {
		if reflect.ValueOf(dependencies).IsZero() {
			dependencies.Logger = newLogger(OutputFormatText, false)
		}

		var appstoreErr *appstore.Error
		if errors.As(err, &appstoreErr) {
			dependencies.Logger.Verbose().Stack().
				Err(err).
				Interface("metadata", appstoreErr.Metadata).
				Send()
		} else {
			dependencies.Logger.Verbose().Stack().Err(err).Send()
		}

		dependencies.Logger.Error().
			Err(err).
			Bool("success", false).
			Send()

		return 1
	}

	return 0
}
