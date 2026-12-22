# Creates (idempotently) the Authentik forward-auth provider + application for claude-proxy.<domain>, restricted to
# the admins group, and ADDS it to the embedded outpost. Authentik keeps this in its database. Run as root:
#   podman exec -i authentik-server ak shell < scripts/authentik-claude-proxy.py
from authentik.core.models import Application, Group
from authentik.flows.models import Flow
from authentik.outposts.models import Outpost
from authentik.policies.models import PolicyBinding
from authentik.providers.proxy.models import ProxyMode, ProxyProvider

URL = "https://claude-proxy.sandstorm.chat"
provider, created = ProxyProvider.objects.get_or_create(
    name="claude-proxy",
    defaults={
        "mode": ProxyMode.FORWARD_SINGLE,
        "external_host": URL,
        "authorization_flow": Flow.objects.get(slug="default-provider-authorization-implicit-consent"),
        "invalidation_flow": Flow.objects.get(slug="default-provider-invalidation-flow"),
    },
)
provider.set_oauth_defaults()
provider.save()
app, _ = Application.objects.get_or_create(
    slug="claude-proxy", defaults={"name": "Claude proxy admin", "provider": provider}
)
group = Group.objects.get(name="authentik Admins")
PolicyBinding.objects.get_or_create(target=app, group=group, defaults={"order": 0})
outpost = Outpost.objects.get(managed="goauthentik.io/outposts/embedded")
outpost.providers.add(provider)
outpost.save()
print("FCC_AUTHENTIK ok", "created" if created else "present", "members=%d" % group.users.count())
