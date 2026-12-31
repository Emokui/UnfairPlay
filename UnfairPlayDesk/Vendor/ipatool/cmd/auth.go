package cmd

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/majd/ipatool/v2/pkg/appstore"
	"github.com/majd/ipatool/v2/pkg/keychain"
	"github.com/spf13/cobra"
)

const maxAuthCodeAttempts = 3

func authCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "auth",
		Short: "Authenticate with the App Store",
	}

	cmd.AddCommand(loginCmd())
	cmd.AddCommand(infoCmd())
	cmd.AddCommand(revokeCmd())

	return cmd
}

func loginCmd() *cobra.Command {
	var email, password, authCode string
	var deskConfirm bool

	cmd := &cobra.Command{
		Use:   "login",
		Short: "Login to the App Store",
		RunE: func(cmd *cobra.Command, args []string) error {
			if deskConfirm != (deskSessionFD == 3) {
				return errors.New("desktop login requires profile confirmation")
			}
			interactive := cmd.Context().Value(interactiveKey).(bool)

			if email == "" && !interactive {
				return errors.New("an Apple ID is required when not running in interactive mode; use the \"--email\" flag")
			}

			if email == "" && interactive {
				value, err := readPrompt("enter Apple ID (email address or phone number): ", false)
				if err != nil {
					return fmt.Errorf("failed to read Apple ID: %w", err)
				}
				email = value
			}

			if password == "" && !interactive {
				return errors.New("password is required when not running in interactive mode; use the \"--password\" flag")
			}

			if password == "" && interactive {
				value, err := readPrompt("enter password: ", true)
				if err != nil {
					return fmt.Errorf("failed to read password: %w", err)
				}
				password = value
			}

			dependencies.Logger.Log().Msg("正在准备本地认证；首次需要更新组件，完成后自动复用缓存")

			output, err := guardedLogin(cmd.Context(), dependencies.AppStore, email, password, authCode, interactive, confirmDesktopIdentity)
			if err != nil {
				return err
			}

			logAccountSessionFields(
				dependencies.Logger.Log().Str("name", output.Account.Name),
				dependencies.AppStore,
				output.Account,
			).
				Bool("success", true).
				Send()

			return nil
		},
	}

	cmd.Flags().StringVarP(&email, "email", "e", "", "Apple ID email address or phone number (required)")
	cmd.Flags().StringVarP(&password, "password", "p", "", "password for the Apple ID (required)")
	cmd.Flags().StringVar(&authCode, "auth-code", "", "2FA code for the Apple ID")
	cmd.Flags().BoolVar(&deskConfirm, "desk-confirm-login", false, "wait for profile binding before saving credentials")
	_ = cmd.Flags().MarkHidden("desk-confirm-login")

	return cmd
}

func confirmDesktopIdentity(account appstore.Account) error {
	// A unique response prevents a delayed credential or verification reply from
	// approving the wrong login. No credential is sent to the desktop here.
	challenge := rand.Text()
	logAccountSessionFields(dependencies.Logger.Log(), dependencies.AppStore, account).
		Str("loginReady", challenge).Send()
	reply, err := readLine(os.Stdin)
	if err != nil || reply != "commit-"+challenge {
		return errors.New("desktop rejected login identity")
	}
	return nil
}

func guardedLogin(ctx context.Context, store appstore.AppStore, email, password, code string, interactive bool, confirm func(appstore.Account) error) (appstore.LoginOutput, error) {
	if deskSessionFD != 3 {
		return runInteractiveLogin(ctx, store, email, password, code, interactive)
	}
	session, ok := dependencies.Keychain.(keychain.LoginSession)
	jar, jarOK := dependencies.CookieJar.(*sessionCookieJar)
	if !ok || !jarOK {
		return appstore.LoginOutput{}, errors.New("desktop session cannot stage login")
	}
	if err := session.BeginLogin(); err != nil {
		return appstore.LoginOutput{}, err
	}
	jar.mu.Lock()
	jar.pendingLogin = true
	jar.mu.Unlock()
	// On rejection, leave the in-memory jar unsavable until the command exits.
	result, err := runInteractiveLogin(ctx, store, email, password, code, interactive)
	if err == nil {
		err = confirm(result.Account)
	}
	if err == nil {
		err = ctx.Err()
	}
	if err != nil {
		return appstore.LoginOutput{}, errors.Join(err, session.FinishLogin(false))
	}
	if err = session.FinishLogin(true); err != nil {
		return appstore.LoginOutput{}, fmt.Errorf("commit desktop login: %w", err)
	}
	// The profile must follow the already persisted identity even if saving cookies fails.
	if dependencies.Logger != nil {
		dependencies.Logger.Log().Bool("loginCommitted", true).Send()
	}
	jar.mu.Lock()
	jar.pendingLogin = false
	jar.mu.Unlock()
	if err = jar.Save(); err != nil {
		return appstore.LoginOutput{}, fmt.Errorf("save desktop cookies: %w", err)
	}
	return result, nil
}

func runInteractiveLogin(ctx context.Context, store appstore.AppStore, email, password, authCode string, interactive bool) (appstore.LoginOutput, error) {
	authCodeRequested := false
	authCodeAttempts := 0
	if authCode != "" {
		authCodeAttempts = 1
	}

	for {
		if dependencies.Logger != nil {
			dependencies.Logger.Verbose().
				Str("email", email).
				Bool("authCodeProvided", authCode != "").
				Msg("logging in")
		}

		output, err := store.Login(appstore.LoginInput{
			Context:  ctx,
			Email:    email,
			Password: password,
			AuthCode: authCode,
		})
		if err == nil {
			return output, nil
		}

		if !interactive {
			if authCode == "" && canProvideVerificationCode(err) {
				return appstore.LoginOutput{}, fmt.Errorf("%w; if Apple sent a code, retry with --auth-code", err)
			}

			return appstore.LoginOutput{}, err
		}

		prompt, allowBlank, ok := nextAuthCodePrompt(err, interactive, authCodeRequested, authCodeAttempts)
		if !ok {
			return appstore.LoginOutput{}, err
		}

		authCodeRequested = true
		authCodeAttempts++

		code, readErr := readPrompt(prompt, false)
		if readErr != nil {
			return appstore.LoginOutput{}, fmt.Errorf("failed to read auth code: %w", readErr)
		}

		if allowBlank && strings.TrimSpace(code) == "" {
			return appstore.LoginOutput{}, err
		}

		authCode = code
	}
}

func canProvideVerificationCode(err error) bool {
	return errors.Is(err, appstore.ErrAuthCodeRequired) || errors.Is(err, appstore.ErrAuthenticationAmbiguous)
}

func nextAuthCodePrompt(err error, interactive, authCodeRequested bool, authCodeAttempts int) (string, bool, bool) {
	if !interactive || authCodeAttempts >= maxAuthCodeAttempts {
		return "", false, false
	}

	if errors.Is(err, appstore.ErrAuthCodeRequired) {
		if authCodeRequested {
			return "invalid 2FA code, please try again: ", false, true
		}

		return "enter 2FA code: ", false, true
	}

	if errors.Is(err, appstore.ErrAuthenticationAmbiguous) && !authCodeRequested && authCodeAttempts == 0 {
		return "Apple could not confirm sign-in. If you received a code, enter it or leave blank: ", true, true
	}

	if errors.Is(err, appstore.ErrInvalidAuthCode) ||
		(authCodeRequested && (errors.Is(err, appstore.ErrVerificationRejected) || errors.Is(err, appstore.ErrInvalidCredentials))) {
		return "invalid 2FA code, please try again: ", false, true
	}

	return "", false, false
}

// nolint:wrapcheck
func infoCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "info",
		Short: "Show current account info",
		RunE: func(cmd *cobra.Command, args []string) error {
			output, err := dependencies.AppStore.AccountInfo()
			if err != nil {
				return err
			}

			logAccountSessionFields(
				dependencies.Logger.Log().Str("name", output.Account.Name),
				dependencies.AppStore,
				output.Account,
			).
				Bool("success", true).
				Send()

			return nil
		},
	}
}

// nolint:wrapcheck
func revokeCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "revoke",
		Short: "Revoke your App Store credentials",
		RunE: func(cmd *cobra.Command, args []string) error {
			err := dependencies.AppStore.Revoke()
			if err != nil {
				return err
			}
			if err := removeSessionCookies(activeStateDirectory); err != nil {
				return err
			}

			dependencies.Logger.Log().Bool("success", true).Send()

			return nil
		},
	}
}
