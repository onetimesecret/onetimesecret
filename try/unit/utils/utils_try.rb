# try/unit/utils/utils_try.rb
#
# frozen_string_literal: true

# These tryouts test the functionality of the Onetime::Utils module.
# The Utils module provides various utility functions used throughout
# the Onetime application.
#
# We're testing various aspects of the Utils module, including:
# 1. Generation of random strands
# 2. Email address obfuscation
#
# These tests aim to ensure that the utility functions work correctly,
# which is crucial for various operations in the Onetime application,
# such as generating unique identifiers and protecting user privacy.
#
# The tryouts simulate different scenarios of using the Utils module
# without needing to run the full application, allowing for targeted
# testing of these specific functionalities.

require_relative '../../support/test_helpers'

# Familia.debug = true



OT.boot! :test, false
@original_fortunes = Onetime::Utils.instance_variable_get(:@fortunes)

## Create a strand
Onetime::Utils.strand.class
#=> String

## strand is 12 chars by default
Onetime::Utils.strand.size
#=> 12

## strand can be n chars
Onetime::Utils.strand(20).size
#=> 20

## strand complexity path (all character sets) honors the requested length
Onetime::Utils.strand(16, { 'uppercase' => true, 'lowercase' => true, 'numbers' => true, 'symbols' => true }).size
#=> 16

## strand complexity path guarantees at least one char from each enabled set
## (symbols matched as any non-alphanumeric char, since the password only draws
## from the upper/lower/digit/symbol sets)
pw = Onetime::Utils.strand(16, { 'uppercase' => true, 'lowercase' => true, 'numbers' => true, 'symbols' => true })
[!!(pw =~ /[A-Z]/), !!(pw =~ /[a-z]/), !!(pw =~ /[0-9]/), !!(pw =~ /[^A-Za-z0-9]/)]
#=> [true, true, true, true]

## strand complexity path draws from SecureRandom, not Ruby's seedable PRNG.
## With len == set count there are no fill chars, so the whole password comes
## from the guaranteed-char sampling + final shuffle. Seeding Kernel#srand
## identically would make the output reproducible if those used the default
## (Mersenne Twister) PRNG; SecureRandom makes them differ.
@cx_opts = { 'uppercase' => true, 'lowercase' => true, 'numbers' => true, 'symbols' => true, 'exclude_ambiguous' => false }
Kernel.srand(99)
strand_a = Onetime::Utils.strand(4, @cx_opts)
Kernel.srand(99)
strand_b = Onetime::Utils.strand(4, @cx_opts)
strand_a == strand_b
#=> false

## Obscure email address (standard email)
Onetime::Utils.obscure_email('tryouts@onetimesecret.com')
#=> 'tr***@o***.com'

## Obscure email address (4 chars local)
Onetime::Utils.obscure_email('dave@onetimesecret.com')
#=> 'da***@o***.com'

## Obscure email address (2 chars local - at MIN_LOCAL threshold)
Onetime::Utils.obscure_email('dm@onetimesecret.com')
#=> 'dm@o***.com'

## Obscure email address (single char local - below MIN_LOCAL)
Onetime::Utils.obscure_email('r@onetimesecret.com')
#=> 'r@o***.com'

## Obscure email address (long local and domain)
Onetime::Utils.obscure_email('readyreadyreadyready@onetimesecretonetimesecretonetimesecret.com')
#=> 're***@o***.com'

## Obscure email in sentence context
Onetime::Utils.obscure_email('Contact tom@myspace.com please')
#=> 'Contact to***@m***.com please'

## Obscure email with country-code TLD (.co.uk)
Onetime::Utils.obscure_email('user@example.co.uk')
#=> 'us***@e***.co.uk'

## Obscure email with subdomain
Onetime::Utils.obscure_email('admin@mail.example.org')
#=> 'ad***@m***.org'

## Obscure multiple emails in text
Onetime::Utils.obscure_email('From: alice@foo.com To: bob@bar.org')
#=> 'From: al***@f***.com To: bo***@b***.org'

## Obscure email with plus addressing
Onetime::Utils.obscure_email('user+tag@example.com')
#=> 'us***@e***.com'

## Obscure email with dots in local part
Onetime::Utils.obscure_email('first.last@example.com')
#=> 'fi***@e***.com'

## Handle nil input gracefully
Onetime::Utils.obscure_email(nil)
#=> nil

## Handle empty string gracefully
Onetime::Utils.obscure_email('')
#=> ''

## Handle text without email addresses
Onetime::Utils.obscure_email('No email here')
#=> 'No email here'

## Handle complex TLD (.com.au)
Onetime::Utils.obscure_email('user@domain.com.au')
#=> 'us***@d***.com.au'

## Handle invalid UTF-8 bytes outside the address (gsub would raise; drop them, mask the rest)
Onetime::Utils.obscure_email("note\xFF user@example.com")
#=> 'note us***@e***.com'

## Handle invalid UTF-8 bytes tagged as binary (gsub would raise Encoding::CompatibilityError)
Onetime::Utils.obscure_email("user@example.com \xFF".dup.force_encoding(Encoding::ASCII_8BIT))
#=> 'us***@e***.com '

## Invalid byte INSIDE the local part still masks (an un-normalized U+FFFD here
## would break the pattern match and print the whole address in the clear)
Onetime::Utils.obscure_email("us\xFFer@example.com")
#=> 'us***@e***.com'

## A U+FFFD ALREADY in the local part still masks: the diagnose op scrubs its
## Result in marker mode, so obscure_email's input arrives pre-marked
Onetime::Utils.obscure_email("us\u{FFFD}er@example.com")
#=> 'us***@e***.com'

## A U+FFFD already in the domain still masks
Onetime::Utils.obscure_email("user@exa\u{FFFD}mple.com")
#=> 'us***@e***.com'

## Marker-mode scrub output feeds back through the mask intact (the exact
## op -> CLI adapter hand-off)
Onetime::Utils.obscure_email(Onetime::Utils.utf8_safe("login:locked:us\xFFer@example.com", replacement: "\u{FFFD}"))
#=> 'login:locked:us***@e***.com'

## Invalid byte INSIDE the domain still masks
Onetime::Utils.obscure_email("user@exa\xFFmple.com")
#=> 'us***@e***.com'

## Invalid byte inside an address embedded in a rate-limiter key still masks
Onetime::Utils.obscure_email("login:locked:us\xFFer@example.com")
#=> 'login:locked:us***@e***.com'

## Invalid byte inside an address on a binary-tagged string still masks
Onetime::Utils.obscure_email("login:locked:us\xFFer@example.com".dup.force_encoding(Encoding::ASCII_8BIT))
#=> 'login:locked:us***@e***.com'

## Unicode local part is masked (Truemail accepts these, so they are storable)
Onetime::Utils.obscure_email('josé@example.com')
#=> 'jo***@e***.com'

## Unicode domain (IDN) is masked
Onetime::Utils.obscure_email('user@пример.рф')
#=> 'us***@п***.рф'

## utf8_safe leaves valid text alone
Onetime::Utils.utf8_safe('plain text')
#=> 'plain text'

## utf8_safe drops invalid bytes by default (presentation choice, not a safety
## one — obscure_email normalizes markers itself, so redaction is safe either way)
Onetime::Utils.utf8_safe("us\xFFer")
#=> 'user'

## utf8_safe marks invalid bytes when a caller asks for the marker (what the
## diagnose op does, so colonel keeps the corruption signal)
Onetime::Utils.utf8_safe("us\xFFer", replacement: "\u{FFFD}")
#=> "us\u{FFFD}er"

## The marker constant is shared between the producers and obscure_email so they
## cannot drift onto different markers
Onetime::Utils.utf8_safe("us\xFFer", replacement: Onetime::Utils::Strings::UNICODE_REPLACEMENT_CHAR)
#=> "us\u{FFFD}er"

## random_fortune returns a string
## Create a mock fortunes collection
mock_fortunes = ["Fortune favors the bold.", "The early bird gets the worm."]
Onetime::Utils.fortunes = mock_fortunes
Onetime::Utils.random_fortune.class
#=> String

## random_fortune returns a trimmed fortune
## With trailing whitespace
mock_fortunes = ["Fortune with trailing space   "]
Onetime::Utils.fortunes = mock_fortunes
Onetime::Utils.random_fortune
#=> "Fortune with trailing space"

## random_fortune handles errors gracefully
## Create object that will raise error when random is called
error_fortunes = Object.new
def error_fortunes.random
  raise StandardError, "Test error"
end
Onetime::Utils.fortunes = error_fortunes
Onetime::Utils.random_fortune
#=> "Unexpected outcomes bring valuable lessons."

## normalize_email lowercases ASCII
OT::Utils.normalize_email('Alice@EXAMPLE.COM')
#=> 'alice@example.com'

## normalize_email strips leading/trailing whitespace and tabs
OT::Utils.normalize_email("  \t user@example.com \t ")
#=> 'user@example.com'

## normalize_email NFC: NFD input (e + combining accent) matches NFC input
nfd = "e\u0301@example.com"  # e + combining acute
nfc = "\u00E9@example.com"   # e-acute precomposed
OT::Utils.normalize_email(nfd) == OT::Utils.normalize_email(nfc)
#=> true

## normalize_email NFC: result uses composed form
OT::Utils.normalize_email("e\u0301@example.com")
#=> "\u00E9@example.com"

## normalize_email folds German umlaut U+00DC to lowercase
OT::Utils.normalize_email("\u00DC ser@example.com")
#=> "\u00FC ser@example.com"

## normalize_email folds Turkish dotted I (U+0130) consistently
result = OT::Utils.normalize_email("\u0130@example.com")
result == "i\u0307@example.com"
#=> true

## normalize_email folds lowercase eszett to ss (Unicode case folding)
OT::Utils.normalize_email("stra\u00DFe@example.com")
#=> "strasse@example.com"

## normalize_email folds capital eszett U+1E9E to ss
OT::Utils.normalize_email("\u1E9E@example.com")
#=> "ss@example.com"

## normalize_email folds Cyrillic uppercase to lowercase
OT::Utils.normalize_email("\u0414\u041C@example.com")
#=> "\u0434\u043C@example.com"

## normalize_email is idempotent
input = "  Alice@EXAMPLE.COM  "
once = OT::Utils.normalize_email(input)
twice = OT::Utils.normalize_email(once)
once == twice
#=> true

## normalize_email handles nil input
OT::Utils.normalize_email(nil)
#=> ''

## normalize_email handles empty string
OT::Utils.normalize_email('')
#=> ''

## normalized_email? accepts an address that is stored as it is
[OT::Utils.normalized_email?('alice@example.com'), OT::Utils.normalized_email?("\u00E9@example.com")]
#=> [true, true]

## normalized_email? refuses an address that normalization turns into another one
["stra\u00DFe@example.com", "\uFB01x@example.com", "a\u1FEFb@example.com", 'Alice@example.com'].map { |address| OT::Utils.normalized_email?(address) }
#=> [false, false, false, false]

## same_mailbox? ignores case and surrounding whitespace
OT::Utils.same_mailbox?(' Alice@EXAMPLE.com', 'alice@example.com')
#=> true

## same_mailbox? does not equate two addresses that only folding makes equal
OT::Utils.same_mailbox?('u@straße.example.com', 'u@strasse.example.com')
#=> false

## same_mailbox? matches a fold-unstable address against itself in another case
OT::Utils.same_mailbox?('U@STRAßE.example.com', 'u@straße.example.com')
#=> true

## same_mailbox? is false for different addresses
OT::Utils.same_mailbox?('a@example.com', 'b@example.com')
#=> false

## same_mailbox? is false when either side is blank
[OT::Utils.same_mailbox?('', ''), OT::Utils.same_mailbox?(nil, 'a@example.com')]
#=> [false, false]

## same_mailbox? reads an address a SQL_ASCII connection returns BINARY-tagged
OT::Utils.same_mailbox?('alice@example.com'.b, 'Alice@example.com')
#=> true

## same_mailbox? reads UTF-8 bytes tagged BINARY as the address they spell
OT::Utils.same_mailbox?('u@straße.example.com'.b, 'U@STRAßE.example.com')
#=> true

## same_mailbox? is false for bytes that are not UTF-8 (no address to compare, nothing scrubbed into a match)
[OT::Utils.same_mailbox?("a\xFF@example.com".b, 'a@example.com'), OT::Utils.same_mailbox?('a@example.com', "a@example.com\xFF".b)]
#=> [false, false]

Onetime::Utils.instance_variable_set(:@fortunes, @original_fortunes)
