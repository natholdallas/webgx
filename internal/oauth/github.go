package oauth

import (
	"errors"

	"webgx/internal/client"
	"webgx/internal/conf"
)

// GitHubExchange trades an authorization code for the GitHub profile using the
// registered redirect URI from the configuration. The numeric GitHub ID is the
// stable login subject; a missing or private email is not an error.
func GitHubExchange(code string) (client.GitHubUser, error) {
	if !conf.App.OauthGitHubEnabled {
		return client.GitHubUser{}, errors.New("github oauth not enabled")
	}
	if conf.App.OauthGitHubClientID == "" ||
		conf.App.OauthGitHubClientSecret == "" ||
		conf.App.OauthGitHubRedirectURI == "" {
		return client.GitHubUser{}, errors.New("github oauth not configured")
	}
	token, err := client.GitHubToken(code, conf.App.OauthGitHubRedirectURI)
	if err != nil {
		return client.GitHubUser{}, err
	}
	user, err := client.GitHubUserInfo(token)
	if err != nil {
		return client.GitHubUser{}, err
	}
	if user.ID == 0 {
		return client.GitHubUser{}, errors.New("github user info missing id")
	}
	return user, nil
}
