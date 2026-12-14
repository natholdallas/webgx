package std

import (
	"github.com/gofiber/fiber/v3"

	"webgx/internal/conf"
)

// Config is the public app configuration consumed by the frontend so it can
// build media URLs and render the available OAuth login providers.
type Config struct {
	Media     string      `json:"media"`        // media base (route path or full domain)
	MediaSize int         `json:"mediaMaxSize"` // max single upload size (MB)
	Oauth     OauthConfig `json:"oauth"`        // enabled third-party login providers
} //	@name	Config

type OauthConfig struct {
	Google   *GoogleOauth   `json:"google,omitempty"`
	GitHub   *GitHubOauth   `json:"github,omitempty"`
	Telegram *TelegramOauth `json:"telegram,omitempty"`
} //	@name	OauthConfig

type GoogleOauth struct {
	Enabled     bool   `json:"enabled"`
	ClientID    string `json:"clientId"`
	RedirectURI string `json:"redirectUri"`
} //	@name	GoogleOauth

type GitHubOauth struct {
	Enabled     bool   `json:"enabled"`
	ClientID    string `json:"clientId"`
	RedirectURI string `json:"redirectUri"`
} //	@name	GitHubOauth

type TelegramOauth struct {
	Enabled     bool   `json:"enabled"`
	BotUsername string `json:"botUsername"`
} //	@name	TelegramOauth

// FindConfig godoc
//
//	@Summary		Get app config
//	@Description	Public app configuration: media base URL and fully configured OAuth providers
//	@Tags			Config
//	@ID				findConfig
//	@Produce		json
//	@Success		200	{object}	Config
//	@Router			/api/v1/config [get]
func FindConfig(c fiber.Ctx) error {
	v := Config{
		Media:     conf.App.MediaBase(),
		MediaSize: conf.App.MediaMaxSize,
	}
	if googleConfigured() {
		v.Oauth.Google = &GoogleOauth{
			Enabled:     true,
			ClientID:    conf.App.OauthGoogleClientID,
			RedirectURI: conf.App.OauthGoogleRedirectURI,
		}
	}
	if githubConfigured() {
		v.Oauth.GitHub = &GitHubOauth{
			Enabled:     true,
			ClientID:    conf.App.OauthGitHubClientID,
			RedirectURI: conf.App.OauthGitHubRedirectURI,
		}
	}
	if telegramConfigured() {
		v.Oauth.Telegram = &TelegramOauth{
			Enabled:     true,
			BotUsername: conf.App.OauthTelegramBotName,
		}
	}
	return c.JSON(v)
}

// googleConfigured reports whether Google sign-in has everything the frontend
// needs to build an authorization URL. A provider that is enabled but missing
// credentials must not be advertised, or the button opens a dead redirect.
func googleConfigured() bool {
	return conf.App.OauthGoogleEnabled &&
		conf.App.OauthGoogleClientID != "" &&
		conf.App.OauthGoogleClientSecret != "" &&
		conf.App.OauthGoogleRedirectURI != ""
}

// githubConfigured reports whether GitHub sign-in is fully configured.
func githubConfigured() bool {
	return conf.App.OauthGitHubEnabled &&
		conf.App.OauthGitHubClientID != "" &&
		conf.App.OauthGitHubClientSecret != "" &&
		conf.App.OauthGitHubRedirectURI != ""
}

// telegramConfigured reports whether the Telegram widget can be rendered.
func telegramConfigured() bool {
	return conf.App.OauthTelegramEnabled &&
		conf.App.OauthTelegramBotToken != "" &&
		conf.App.OauthTelegramBotName != ""
}
