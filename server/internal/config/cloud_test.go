package config

import "testing"

func TestNormalizeEnvironment(t *testing.T) {
	cases := []struct {
		raw, want string
	}{
		{"production", EnvProduction},
		{" PRODUCTION ", EnvProduction},
		{"staging", EnvStaging},
		{"\tStaging\n", EnvStaging},
		{"local", EnvUnknown},
		{"", EnvUnknown},
		{"qa", EnvUnknown},
	}
	for _, tc := range cases {
		if got := NormalizeEnvironment(tc.raw); got != tc.want {
			t.Errorf("NormalizeEnvironment(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
}

func TestLoadCloudEnvironment(t *testing.T) {
	t.Setenv("DATABASE_URL", "postgres://user:pass@localhost:5432/test")
	t.Setenv("LLM_API_KEY", "test-key")
	cases := []struct {
		raw, want string
	}{
		{"", EnvProduction}, // unset or empty: old production compose compatibility
		{"production", EnvProduction},
		{"staging", EnvStaging},
		{" STAGING ", EnvStaging},
		{"local", EnvUnknown}, // local is not a valid cloud environment
		{"qa", EnvUnknown},
	}
	for _, tc := range cases {
		t.Setenv("APP_ENV", tc.raw)
		cfg := LoadCloud()
		if cfg.Environment != tc.want {
			t.Errorf("APP_ENV=%q: Environment = %q, want %q", tc.raw, cfg.Environment, tc.want)
		}
	}
}
