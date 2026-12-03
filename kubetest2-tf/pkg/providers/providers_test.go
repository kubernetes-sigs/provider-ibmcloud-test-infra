package providers

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeSecretFile(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "secret")
	if err := os.WriteFile(p, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestResolveSecretFromFile(t *testing.T) {
	tests := []struct {
		name    string
		file    func(t *testing.T) string
		want    string
		wantErr string
	}{
		{
			name: "no file returns empty",
			file: func(*testing.T) string { return "" },
			want: "",
		},
		{
			name: "file content is trimmed",
			file: func(t *testing.T) string { return writeSecretFile(t, "  file-secret\n") },
			want: "file-secret",
		},
		{
			name:    "missing file",
			file:    func(t *testing.T) string { return filepath.Join(t.TempDir(), "absent") },
			wantErr: "failed to read",
		},
		{
			name:    "empty file",
			file:    func(t *testing.T) string { return writeSecretFile(t, " \n\t") },
			wantErr: "is empty",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := ResolveSecretFromFile(tt.file(t), "api-key-file")
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want containing %q", err, tt.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got != tt.want {
				t.Errorf("got %q, want %q", got, tt.want)
			}
		})
	}
}

func TestResolveSecretFromFile_ErrorsDoNotIncludeValues(t *testing.T) {
	const fileSecret = "file-secret-value"
	cases := map[string]string{
		"missing": filepath.Join(t.TempDir(), "absent"),
		"empty":   writeSecretFile(t, "\n"),
	}
	for name, file := range cases {
		t.Run(name, func(t *testing.T) {
			_, err := ResolveSecretFromFile(file, "api-key-file")
			if err == nil {
				t.Fatal("expected error")
			}
			if strings.Contains(err.Error(), fileSecret) {
				t.Errorf("error included a credential value: %v", err)
			}
		})
	}
}
