package appstore

import (
	"errors"
	"fmt"
	gohttp "net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/majd/ipatool/v2/pkg/http"
	"howett.net/plist"
)

type availableStorefrontsResult struct {
	Storefronts []availableStorefront `plist:"storefronts"`
}

type availableStorefront struct {
	CountryCode string `plist:"country-code"`
	ID          int64  `plist:"id"`
}

type storefrontBagResult struct {
	StorefrontID            any    `plist:"storeFrontId"`
	CountryCode             string `plist:"currentStorefrontCountryCodeISO2A"`
	AvailableStorefrontsURL string `plist:"available-storefronts"`
	URLBag                  struct {
		AvailableStorefrontsURL string `plist:"available-storefronts"`
	} `plist:"urlBag"`
}

type storefrontMapping struct{ id, country string }

func storefrontIdentifier(storeFront string) string {
	identifier, _, _ := strings.Cut(strings.TrimSpace(storeFront), ",")
	identifier, _, _ = strings.Cut(identifier, "-")

	return strings.TrimSpace(identifier)
}

func storefrontMappingError(storeFront string) error {
	return fmt.Errorf("country code mapping for store front (%s) was not found", storeFront)
}

func countryCodeFromStoreFront(storeFront string) (string, error) {
	identifier := storefrontIdentifier(storeFront)
	for key, val := range storeFronts {
		if identifier == val {
			return key, nil
		}
	}

	return "", storefrontMappingError(storeFront)
}

func (t *appstore) countryCodeFromStoreFront(storeFront string) (string, error) {
	identifier := storefrontIdentifier(storeFront)
	if !validStorefrontIdentifier(identifier) {
		return "", storefrontMappingError(storeFront)
	}

	if !t.disableStaticStorefronts {
		if code, err := countryCodeFromStoreFront(storeFront); err == nil {
			return code, nil
		}
	}

	if t.storefrontBagClient == nil {
		return "", storefrontMappingError(storeFront)
	}

	mapping, err := t.discoverStorefront(storeFront, "")
	if err != nil {
		return "", err
	}

	return mapping.country, nil
}

func (t *appstore) discoverStorefrontID(countryCode string) (string, error) {
	countryCode = strings.ToUpper(strings.TrimSpace(countryCode))
	if !validStorefrontCountry(countryCode) {
		return "", fmt.Errorf("invalid storefront country code (%s)", countryCode)
	}

	if !t.disableStaticStorefronts {
		if id := storeFronts[countryCode]; id != "" {
			return id, nil
		}
	}

	mapping, err := t.discoverStorefront("", countryCode)
	if err != nil {
		return "", err
	}

	return mapping.id, nil
}

// A scoped bag identifies its actual storefront, including countries omitted by
// available-storefronts. Validate both fields: Apple defaults unknown IDs to US
// while echoing the requested ID in the response headers.
func (t *appstore) discoverStorefront(storeFront, country string) (storefrontMapping, error) {
	t.storefrontsMu.Lock()
	defer t.storefrontsMu.Unlock()

	identifier := storefrontIdentifier(storeFront)
	if mapping := findStorefrontMapping(t.storefrontCountryCodes, identifier, country); mapping.id != "" {
		return mapping, nil
	}

	if t.storefrontBagClient == nil {
		return storefrontMapping{}, errors.New("storefront bag client is not configured")
	}

	request := t.bagRequest("")
	if identifier != "" {
		request.Headers["X-Apple-Store-Front"] = strings.TrimSpace(storeFront)
	} else {
		request.URL += "&cc=" + url.QueryEscape(country)
	}

	response, err := t.storefrontBagClient.Send(request)
	if err != nil {
		return storefrontMapping{}, fmt.Errorf("storefront bag request failed: %w", err)
	}

	if response.StatusCode != gohttp.StatusOK {
		return storefrontMapping{}, NewErrorWithMetadata(errors.New("storefront bag request failed"), response)
	}

	bag := response.Data
	id := fmt.Sprint(bag.StorefrontID)
	code := strings.ToUpper(strings.TrimSpace(bag.CountryCode))

	if validStorefrontIdentifier(id) && validStorefrontCountry(code) &&
		(identifier == "" || id == identifier) && (country == "" || code == country) {
		if t.storefrontCountryCodes == nil {
			t.storefrontCountryCodes = make(map[string]string)
		}

		t.storefrontCountryCodes[id] = code

		return storefrontMapping{id: id, country: code}, nil
	}

	// Older bag formats can omit the identity metadata. Their advertised list
	// remains a dynamic fallback; never guess an endpoint or a country mapping.
	endpoint := bag.URLBag.AvailableStorefrontsURL
	if endpoint == "" {
		endpoint = bag.AvailableStorefrontsURL
	}

	if err := t.discoverAvailableStorefronts(endpoint); err != nil {
		return storefrontMapping{}, err
	}

	if mapping := findStorefrontMapping(t.storefrontCountryCodes, identifier, country); mapping.id != "" {
		return mapping, nil
	}

	if identifier != "" {
		return storefrontMapping{}, storefrontMappingError(storeFront)
	}

	return storefrontMapping{}, fmt.Errorf("store front mapping for country code (%s) was not found", country)
}

// Called with storefrontsMu held. Partial mappings from scoped bags do not mean
// the full list has been loaded, and loading it must preserve those mappings.
func (t *appstore) discoverAvailableStorefronts(endpoint string) error {
	if t.storefrontListLoaded {
		return nil
	}

	if t.storefrontClient == nil {
		return errors.New("storefront client is not configured")
	}

	u, err := url.Parse(endpoint)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Fragment != "" || (u.Port() != "" && u.Port() != "443") ||
		(!strings.EqualFold(u.Hostname(), "apple.com") && !strings.HasSuffix(strings.ToLower(u.Hostname()), ".apple.com")) {
		return errors.New("invalid available-storefronts endpoint in bag")
	}

	res, err := t.storefrontClient.Send(http.Request{
		URL: endpoint, Method: http.MethodGET, ResponseFormat: http.ResponseFormatRaw,
		Headers: map[string]string{"Accept": "application/xml", "User-Agent": storeAuthenticationUserAgent},
	})
	if err != nil {
		return fmt.Errorf("available storefronts request failed: %w", err)
	}

	if res.StatusCode != gohttp.StatusOK {
		return NewErrorWithMetadata(errors.New("available storefronts request failed"), res)
	}

	var result availableStorefrontsResult
	if _, err := plist.Unmarshal(res.Data, &result); err != nil {
		return fmt.Errorf("failed to decode available storefronts: %w", err)
	}

	countryCodes := make(map[string]string, len(result.Storefronts))
	for _, storefront := range result.Storefronts {
		code := strings.ToUpper(strings.TrimSpace(storefront.CountryCode))
		if storefront.ID > 0 && validStorefrontCountry(code) {
			countryCodes[strconv.FormatInt(storefront.ID, 10)] = code
		}
	}

	if len(countryCodes) == 0 {
		return errors.New("available storefronts response contains no storefronts")
	}

	if t.storefrontCountryCodes == nil {
		t.storefrontCountryCodes = make(map[string]string)
	}

	for id, code := range countryCodes {
		if t.storefrontCountryCodes[id] == "" {
			t.storefrontCountryCodes[id] = code
		}
	}

	t.storefrontListLoaded = true

	return nil
}

func findStorefrontMapping(countryCodes map[string]string, identifier, country string) storefrontMapping {
	if identifier != "" {
		if code := countryCodes[identifier]; code != "" {
			return storefrontMapping{id: identifier, country: code}
		}

		return storefrontMapping{}
	}

	for id, code := range countryCodes {
		if code == country {
			return storefrontMapping{id: id, country: code}
		}
	}

	return storefrontMapping{}
}

func validStorefrontIdentifier(value string) bool {
	identifier, err := strconv.ParseInt(value, 10, 64)

	return err == nil && identifier > 0 && strconv.FormatInt(identifier, 10) == value
}

func validStorefrontCountry(value string) bool {
	return len(value) == 2 && value[0] >= 'A' && value[0] <= 'Z' && value[1] >= 'A' && value[1] <= 'Z'
}

// StorefrontCountryResolver resolves two-letter ISO country codes for both
// static and dynamically discovered Apple storefront identifiers.
type StorefrontCountryResolver interface {
	ResolveStorefrontCountry(storeFront string) string
}

func (t *appstore) ResolveStorefrontCountry(storeFront string) string {
	code, err := t.countryCodeFromStoreFront(storeFront)
	if err != nil {
		return ""
	}

	return code
}

func ResolveAccountCountry(store AppStore, storeFront string) string {
	if strings.TrimSpace(storeFront) == "" {
		return ""
	}

	if code, err := countryCodeFromStoreFront(storeFront); err == nil {
		return code
	}

	if resolver, ok := store.(StorefrontCountryResolver); ok {
		return resolver.ResolveStorefrontCountry(storeFront)
	}

	return ""
}

var storeFronts = map[string]string{
	"AE": "143481",
	"AF": "143610",
	"AG": "143540",
	"AI": "143538",
	"AL": "143575",
	"AM": "143524",
	"AO": "143564",
	"AR": "143505",
	"AT": "143445",
	"AU": "143460",
	"AZ": "143568",
	"BA": "143612",
	"BB": "143541",
	"BD": "143490",
	"BE": "143446",
	"BF": "143578",
	"BG": "143526",
	"BH": "143559",
	"BJ": "143576",
	"BM": "143542",
	"BN": "143560",
	"BO": "143556",
	"BR": "143503",
	"BS": "143539",
	"BT": "143577",
	"BW": "143525",
	"BY": "143565",
	"BZ": "143555",
	"CA": "143455",
	"CD": "143613",
	"CG": "143582",
	"CH": "143459",
	"CI": "143527",
	"CL": "143483",
	"CM": "143574",
	"CN": "143465",
	"CO": "143501",
	"CR": "143495",
	"CV": "143580",
	"CY": "143557",
	"CZ": "143489",
	"DE": "143443",
	"DK": "143458",
	"DM": "143545",
	"DO": "143508",
	"DZ": "143563",
	"EC": "143509",
	"EE": "143518",
	"EG": "143516",
	"ES": "143454",
	"FI": "143447",
	"FJ": "143583",
	"FM": "143591",
	"FR": "143442",
	"GA": "143614",
	"GB": "143444",
	"GD": "143546",
	"GE": "143615",
	"GH": "143573",
	"GM": "143584",
	"GR": "143448",
	"GT": "143504",
	"GW": "143585",
	"GY": "143553",
	"HK": "143463",
	"HN": "143510",
	"HR": "143494",
	"HU": "143482",
	"ID": "143476",
	"IE": "143449",
	"IL": "143491",
	"IN": "143467",
	"IQ": "143617",
	"IS": "143558",
	"IT": "143450",
	"JM": "143511",
	"JO": "143528",
	"JP": "143462",
	"KE": "143529",
	"KG": "143586",
	"KH": "143579",
	"KN": "143548",
	"KR": "143466",
	"KW": "143493",
	"KY": "143544",
	"KZ": "143517",
	"LA": "143587",
	"LB": "143497",
	"LC": "143549",
	"LI": "143522",
	"LK": "143486",
	"LR": "143588",
	"LT": "143520",
	"LU": "143451",
	"LV": "143519",
	"LY": "143567",
	"MA": "143620",
	"MD": "143523",
	"ME": "143619",
	"MG": "143531",
	"MK": "143530",
	"ML": "143532",
	"MM": "143570",
	"MN": "143592",
	"MO": "143515",
	"MR": "143590",
	"MS": "143547",
	"MT": "143521",
	"MU": "143533",
	"MV": "143488",
	"MW": "143589",
	"MX": "143468",
	"MY": "143473",
	"MZ": "143593",
	"NA": "143594",
	"NE": "143534",
	"NG": "143561",
	"NI": "143512",
	"NL": "143452",
	"NO": "143457",
	"NP": "143484",
	"NR": "143606",
	"NZ": "143461",
	"OM": "143562",
	"PA": "143485",
	"PE": "143507",
	"PG": "143597",
	"PH": "143474",
	"PK": "143477",
	"PL": "143478",
	"PT": "143453",
	"PW": "143595",
	"PY": "143513",
	"QA": "143498",
	"RO": "143487",
	"RS": "143500",
	"RU": "143469",
	"RW": "143621",
	"SA": "143479",
	"SB": "143601",
	"SC": "143599",
	"SE": "143456",
	"SG": "143464",
	"SI": "143499",
	"SK": "143496",
	"SL": "143600",
	"SN": "143535",
	"SR": "143554",
	"ST": "143598",
	"SV": "143506",
	"SZ": "143602",
	"TC": "143552",
	"TD": "143581",
	"TH": "143475",
	"TJ": "143603",
	"TM": "143604",
	"TN": "143536",
	"TO": "143608",
	"TR": "143480",
	"TT": "143551",
	"TW": "143470",
	"TZ": "143572",
	"UA": "143492",
	"UG": "143537",
	"US": "143441",
	"UY": "143514",
	"UZ": "143566",
	"VC": "143550",
	"VE": "143502",
	"VG": "143543",
	"VN": "143471",
	"VU": "143609",
	"XK": "143624",
	"YE": "143571",
	"ZA": "143472",
	"ZM": "143622",
	"ZW": "143605",
}
