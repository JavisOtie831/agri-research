from django import template

from core.masking import mask_email

register = template.Library()
register.filter("mask_email", mask_email)


@register.filter
def labelize(value):
    return str(value).replace("_", " ").capitalize()
