package retained

import (
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
)

// The projected CA identifies the cluster trust domain. A CA bundle change
// also requires approval. No namespace, node or PV read permissions are needed.
type binding struct {
	Cluster  string `json:"caSha256"`
	ClaimUID string `json:"claimUID"`
}

var objectName = regexp.MustCompile(`^[a-z0-9][a-z0-9.-]*$`)

func liveClaim(entry declaration) (binding, error) {
	const projection = "/var/run/secrets/kubernetes.io/serviceaccount/"
	ca, err := os.ReadFile(projection + "ca.crt")
	if err != nil {
		return binding{}, err
	}
	token, err := os.ReadFile(projection + "token")
	if err != nil {
		return binding{}, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(ca) {
		return binding{}, errors.New("invalid projected API CA")
	}
	api := net.JoinHostPort(os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT"))
	transport := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}}
	uid, err := getClaim(transport, api, strings.TrimSpace(string(token)), entry)
	if err != nil {
		return binding{}, err
	}
	return binding{Cluster: fmt.Sprintf("%x", sha256.Sum256(ca)), ClaimUID: uid}, nil
}

func getClaim(transport http.RoundTripper, api, token string, entry declaration) (string, error) {
	if token == "" || !objectName.MatchString(entry.Namespace) || !objectName.MatchString(entry.Claim) || !objectName.MatchString(entry.PV) {
		return "", errors.New("invalid claim reference or missing token")
	}
	url := "https://" + api + "/api/v1/namespaces/" + entry.Namespace + "/persistentvolumeclaims/" + entry.Claim
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	client := http.Client{
		Transport:     transport,
		Timeout:       15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	defer client.CloseIdleConnections()
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("claim GET: HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return "", err
	}
	var pvc struct {
		Kind     string
		Metadata struct {
			Namespace, Name, UID string
			DeletionTimestamp    *string
		}
		Spec   struct{ VolumeName string }
		Status struct{ Phase string }
	}
	if err := json.Unmarshal(body, &pvc); err != nil {
		return "", err
	}
	if pvc.Kind != "PersistentVolumeClaim" || pvc.Metadata.Namespace != entry.Namespace || pvc.Metadata.Name != entry.Claim ||
		pvc.Metadata.UID == "" || pvc.Metadata.DeletionTimestamp != nil || pvc.Status.Phase != "Bound" || pvc.Spec.VolumeName != entry.PV {
		return "", fmt.Errorf("expected live PVC %s/%s Bound to %s", entry.Namespace, entry.Claim, entry.PV)
	}
	return pvc.Metadata.UID, nil
}
