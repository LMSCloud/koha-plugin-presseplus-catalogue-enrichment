package Koha::Plugin::De::Presseplus::CatalogueEnrichment;

# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use base qw(Koha::Plugins::Base);
use utf8;

use C4::Context;
use C4::Auth;
use C4::Charset;
use C4::Search;        # enabled_staff_search_views
use C4::Biblio qw( GetMarcFromKohaField GetMarcStructure IsMarcStructureInternal );
use C4::Scrubber;

use Koha::Libraries;
use Koha::BiblioFrameworks;
use Koha::Biblios;
use Koha::Items;
use Koha::ItemTypes;
use Koha::Patrons;
use Koha::CoverImages;
use Koha::Serials;
use Koha::Serial::Items;
use Koha::DateUtils qw( dt_from_string output_pref );

use DateTime;
use Date::Calc qw( Today );
use GD::Image;
use LWP::UserAgent;
use HTTP::Request;
use JSON qw( decode_json );
use Try::Tiny;
use Koha::Cache::Memory::Lite;

our $VERSION = "0.1.30";
our $MINIMUM_VERSION = "22.11";

our $metadata = {
    name            => 'Catalogue enrichment plugin for Presseplus',
    author          => 'Jonathan Druart & LMSCloud GmbH',
    date_authored   => '2020-07-23',
    date_updated    => "2026-12-20",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     => 'Plugin zur Anreicherung von Katalog- und/oder Exemplarsätzen für Zeitschriftenhefte von Presseplus',
};

sub new {
    my ( $class, $args ) = @_;

    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    my $self = $class->SUPER::new($args);

    return $self;
}

# The CGI object Koha passed to new() (configure, tool), or one created on first
# use for hooks. Never create it in new(): enabled plugins are instantiated while
# Koha::Plugins loads, and a CGI object reads the request body from STDIN.
# Hooks must call it before Koha::Plugins::Base methods such as get_template,
# which read $self->{cgi} directly.
sub _cgi {
    my ($self) = @_;
    return $self->{cgi} //= CGI->new;
}

sub tool {
    my ( $self, $args ) = @_;

    my $cgi = $self->_cgi;
    
    my $scrubber = C4::Scrubber->new();
    
    my $toolaction = scalar $cgi->param('toolaction');
    $toolaction = $scrubber->scrub($toolaction) if ( $toolaction );
    
    my $submitted = scalar $cgi->param('submitted');
    $submitted = $scrubber->scrub($submitted) if ( $submitted );
    
    if ( $toolaction && $toolaction eq 'enrichItem' ) {
        $self->enrichItem();
    }
    elsif ( $toolaction && $toolaction eq 'catalogue' ) {
        $self->catalogue();
    }
    elsif ( $submitted ) {
        $self->tool_step2();
    }
    else {
        $self->tool_step1();
    }
}

sub opac_head {
    my ( $self ) = @_;

    return q|
<style>
    /* Above the Bootstrap 5 modal (1055), so the viewer opened from the modal is not hidden behind it */
    .chocolat-wrapper.chocolat-visible {
        z-index: 1060;
    }
    .pp-toc .contents {
        width: 100%;
    }
    .pp-toc {
        white-space: pre-line;
    }
    /* Issue description collapsed to one line; "Mehr lesen" shows it in full */
    #opac-detail #holdingst div.itemnotes.pp-collapsed {
        display: block;
        width: 8em;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
    }
    #opac-detail #holdingst a.pp-readmore {
        cursor: pointer;
    }
    .pp-images {
        text-align: center;
    }
    .pp-images img {
        max-width: 100%;
        max-height: 65vh;
    }
    #cat_additem #itemst 
    #opac-detail #holdingst .bookcover img {
        max-height: 100%;
        max-width: 100%;
        margin: unset;
    }
    #opac-detail #holdingst .cover-image img {
        max-width: 100%;
        margin: unset;
    }
</style>
    |;
}

sub opac_js {
    my ( $self ) = @_;

    return q?
    <script>
    ? . $self->getBstrapModal() . $self->getNoteHelpers() . q?
    var setItemNotesCSS = false;
    $(document).ready( function() {
        if ( $("#opac-detail #holdingst .bookcover .local-coverimg img").length > 0 ) {
            if ( $("#opac-detail #holdingst .bookcover .local-coverimg img").parents("tr").find("td.notes").text().length > 0) {
                setItemNotesCSS = true;
            }
        }
    ? .
    ( $self->retrieve_data('opac_item_cover_view_with_content') ? q|
        if ( $("#opac-detail").length > 0 ) { // We are on the opac-detail page

            // Bootstrap 5 markup, appended to the body: inside the page wrapper the modal ended up below its backdrop
            let pp_modal = $('<div id="pp-modal" class="modal" tabindex="-1" aria-labelledby="pp-modal-title" aria-hidden="true"><div class="modal-dialog modal-dialog-centered modal-dialog-scrollable"><div class="modal-content"><div class="modal-header"><h2 class="modal-title fs-5" id="pp-modal-title"></h2><button type="button" class="btn-close" data-bs-dismiss="modal" aria-label="Schließen"></button></div><div class="modal-body"><div class="row"><div class="pp-images-col col"><div class="pp-images"></div></div><div class="pp-toc-col col-lg-5"><div class="pp-toc"></div></div></div></div><div class="modal-footer"><div class="pp-show_toc chocolat-image"></div></div></div></div></div>');
            $(pp_modal).find('#pp-modal-title').text( $(".biblio-title").first().text().trim() );
            $(pp_modal).appendTo('body');
            var pp_viewer;

            $("#holdingst .bookcover").each(function() {
                var coverimages_divs = $(this).find('.local-coverimg');
                $(coverimages_divs[0]).find('img').on('click', function(e){
                    var toc = '';
                    var child_notes = $(this).parents("tr").next("tr.child").find("span.dtr-title:contains('Notes')").parent().children("span.dtr-data");
                    if ( ppNotesIn( $(this).parents("tr").find("td.notes") ).trim().length ) {
                        toc = ppNotesIn( $(this).parents("tr").find("td.notes") );
                    }
                    else if ( child_notes.length ) {
                        toc = ppNotesIn( child_notes );
                    }
                    else if ( $(this).parents("#catalogue_detail_biblio").length ) {
                        toc = $("#catalogue_detail_biblio .contents").clone();
                        if ( !toc.length ) {
                            return true;
                        }
                    }
                    // As text: the notes are shown as entered, not parsed as markup
                    if ( typeof toc === 'string' ) {
                        $(".pp-toc").text( toc.trim() );
                    } else {
                        $(".pp-toc").empty().append(toc);
                    }
                    var has_toc = $(".pp-toc").text().trim().length > 0;
                    $("#pp-modal .pp-toc-col").toggle(has_toc);
                    // Wide only when the table of contents sits beside the cover
                    $("#pp-modal .modal-dialog").toggleClass('modal-lg', has_toc);

                    e.stopPropagation();
                    e.preventDefault();

                    var coverimages_divs = $(this).parents('.cover-slider').find('.local-coverimg');

                    var main_image_url = $(coverimages_divs[0]).find('a').attr('href');
                    var main_image = $("<div>", { class: 'chocolat-image', html: $("<a>", {href: main_image_url, html: $("<img>", {src: main_image_url, alt: '' } ) } ) } );
                    $(".pp-images").empty().append(main_image);
                    var toc_a = $(coverimages_divs[1]).find('a');
                    var show_toc = $(toc_a).clone();
                    $(show_toc).text(_("Zeige Inhaltsverzeichnis"));
                    $(".pp-show_toc").empty().append($(show_toc).clone());
                    $("#pp-modal .modal-footer").toggle(toc_a.length > 0);

                    // One viewer at a time: every open used to add another one to the page
                    if ( pp_viewer ) {
                        pp_viewer.destroy();
                    }
                    pp_viewer = Chocolat(document.querySelectorAll('#pp-modal .chocolat-image a'));

                    $('#pp-modal').modal('show');
                    return false;
                });
            });
        }
    | : '') . q%
        if ( $('#holdingst').length > 0 ) {
            var settings;

            if ($.fn.dataTable.isDataTable($('#holdingst'))) {
                // Funktioniert sowohl mit alten als auch neuen DataTables-Versionen
                settings = $('#holdingst').DataTable().settings()[0];
            } else if (typeof $('#holdingst').fnSettings === 'function') {
                // Fallback für sehr alte, nur per fnX-API initialisierte Tabellen
                settings = $('#holdingst').dataTable().fnSettings();
            }

            if (settings) {
                var responsiveInstance = settings._responsive || settings.responsive;
                if ( responsiveInstance ) {
                    responsiveInstance.c.details.display = $.fn.dataTable.Responsive.display.childRow;
                }
            }
        }
        // Cells only: rewriting the <th class="notes"> loses the column title DataTables shows in responsive child rows
        $( "#opac-detail #holdingst td.notes" ).each(function( index ) {
            if ( $(this).children('div.itemnotes').length ) return;
            var newContent = $('<div/>').addClass('itemnotes').text( ppNoteText(this) );
            $(this).empty().append(newContent);
        });
        if ( setItemNotesCSS ) {
            // Collapse the issue description to one line, as before 25.11: display block, so the
            // width and the clipping apply (as a table cell the browser ignored them)
            $( "#opac-detail #holdingst div.itemnotes" ).addClass('pp-collapsed').each(function() {
                ppAddReadMore(this);
            });
        }
        ppBindReadMore('#opac-detail #holdingst');
    });
    </script>
    %;
}

sub intranet_head {
    my ( $self ) = @_;

    return q|
        <style>
            /* div only: since 25.11 the holdings table puts the itemnotes class on the cell itself,
               which nowrap then stretched to the longest line of the table of contents */
            #catalog_detail #holdings_table div.itemnotes, #cat_additem #itemst div.itemnotes  {
              overflow: hidden;
              text-overflow: ellipsis;
              white-space: nowrap;
              width: 8em;
            }
            #catalog_detail #holdings_table a.pp-readmore, #cat_additem #itemst a.pp-readmore {
              cursor: pointer;
            }
            #circ_circulation #issues-table .item-note-public, #circ_returns #checkedintable .item-note-public {
              overflow: hidden;
              text-overflow: ellipsis;
              white-space: nowrap;
              width: 15em;
              display:block;
            }
            .pplinkmore
            {
			  color: inherit;
			  font-style: normal;
			  font-weight: normal;
			}
        </style>
    |;
}

sub getNoteHelpers {
    return q{
        // Text of a note with its line breaks: <br> (25.11 staff table) and newlines (raw notes)
        var ppNoteText = function (el) {
            var copy = $(el).clone();
            copy.find('a.pp-readmore').remove();
            copy.find('br').replaceWith("\n");
            return copy.text();
        };
        // The note in a cell or a responsive child row, without the read-more link
        var ppNotesIn = function (container) {
            var note = $(container).find('div.itemnotes').first();
            return note.length ? ppNoteText(note) : ( $(container).length ? ppNoteText(container) : '' );
        };
        // Link to the full note when the collapsed one is cut off. A note in a hidden tab or
        // responsive column has no width yet, so judge it by its length.
        var ppAddReadMore = function (el) {
            if ( $(el).next('a.pp-readmore').length ) return;
            var text = ppNoteText(el).trim();
            if ( !text.length ) return;
            var cut = el.offsetWidth > 0 ? el.offsetWidth < el.scrollWidth : ( text.length > 15 || text.indexOf("\n") >= 0 );
            if ( cut ) {
                $('<a class="pp-readmore">Mehr lesen</a>').insertAfter(el);
            }
        };
        // Delegated, so the link still works after DataTables moves it into a child row or redraws
        var ppBindReadMore = function (scope) {
            $(document)
                .off('click.presseplusReadMore')
                .on('click.presseplusReadMore', 'a.pp-readmore', function (event) {
                    if ( !$(this).closest(scope).length && !$(this).closest('tr.child').length ) return;
                    event.preventDefault();
                    new BstrapModal('Inhalt', ppNoteText( $(this).prev('div.itemnotes') ), '').Show();
                });
        };
    };
}

sub getBstrapModal {
     return q?
        var BstrapModal = function (title, body, buttons) {
            var title = title || "Details", 
                body = body || "Inhalt", 
                buttons = buttons || [{ Value: "Schließen", Css: "btn-primary", Callback: function (event) { BstrapModal.Close(); } }];
                
            BstrapModal.HtmlEncode = function (value,withBreak) {
                var txt = $('<div/>').text(value).html();
                if ( withBreak ) {
                    txt = txt.split('\n').filter(v => v.trim()).map(content => `<p>${content.trim()}</p>`).join('\n');
                }
                return txt;
            };
            var GetModalStructure = function () {
                var that = this;
                that.Id = BstrapModal.Id = Math.random();
                var buttonshtml = "";
                for (var i = 0; i < buttons.length; i++) {
                    buttonshtml += "<button type='button' class='btn " + 
                    (buttons[i].Css||"") + "' name='btn" + that.Id + 
                    "'>" + (buttons[i].Value||"Schließen") + 
                    "</button>";
                }
                return "\
                <div class='modal' name='dynamiccustommodal' id='" + that.Id + "' tabindex='-1' role='dialog' \
                    data-bs-backdrop='static' aria-labelledby='" + that.Id + "Label' aria-hidden='true'>\
                    <div class='modal-dialog modal-dialog-scrollable'>\
                        <div class='modal-content'>\
                            <div class='modal-header'>\
                                <h2 class='modal-title fs-5' id='" + that.Id + "Label'>" + BstrapModal.HtmlEncode(title) + "</h2>\
                                <button type='button' class='btn-close' data-bs-dismiss='modal' aria-label='Schließen'></button>\
                            </div>\
                            <div class='modal-body'>\
                                <div class='row'>\
                                    <div class='col-xs-12 col-md-12 col-sm-12 col-lg-12'>" + BstrapModal.HtmlEncode(body,true) + "</div>\
                                </div>\
                            </div>\
                            <div class='modal-footer bg-default'>\
                                <div class='col-xs-12 col-sm-12 col-lg-12'>" + buttonshtml + "</div>\
                            </div>\
                        </div>\
                    </div>\
                </div>";
            }();
            BstrapModal.Delete = function () {
                var modals = document.getElementsByName("dynamiccustommodal");
                if (modals.length > 0) document.body.removeChild(modals[0]);
            };
            BstrapModal.Close = function () {
                $(document.getElementById(BstrapModal.Id)).modal('hide');
                BstrapModal.Delete();
            };
            this.Show = function () {
                BstrapModal.Delete();
                document.body.appendChild($(GetModalStructure)[0]);
                var btns = document.querySelectorAll("button[name='btn" + BstrapModal.Id + "']");
                for (var i = 0; i < btns.length; i++) {
                    btns[i].addEventListener("click", buttons[i].Callback || BstrapModal.Close);
                }
                $(document.getElementById(BstrapModal.Id)).modal('show');
            };
        };?;
}

sub intranet_js {
    my ( $self ) = @_;

    my $biblionumber = $self->_cgi->param('biblionumber');
    $biblionumber = int($biblionumber) if ($biblionumber);
    
    my $intranetJSadd = q?
    <script>
    ? . $self->getBstrapModal() . $self->getNoteHelpers();
    
    if ( $biblionumber ) {
        $intranetJSadd .= sprintf q|
        $('<li><a href="/cgi-bin/koha/plugins/run.pl?class=%s&method=tool&toolaction=catalogue&biblionumber=%s">Neues Heft von Presseplus</a></li>').insertAfter($("#newitem").parent());
        |, $self->{metadata}->{class}, $biblionumber;
    } else {
        $intranetJSadd .= q|
        $(document).ready( function(){
            $("#cat_cataloging-home h3:contains('Import')").next("ul").prepend('<li><a class="circ-button" href="/cgi-bin/koha/plugins/run.pl?class=Koha%3A%3APlugin%3A%3ADe%3A%3APresseplus%3A%3ACatalogueEnrichment&method=tool"><i class="fa fa-newspaper-o fa-newspaper"></i> ZS-Heft als Titel (Presseplus)</a>');
        });
        |;
    }
    
    $intranetJSadd .= q?
        $(document).ready( function(){
            if ( $('#cat_additem #itemst').length ) {
                var notesrow = 0;
                var rownum = 0;
                $('#cat_additem #itemst thead tr th').each(function() {
                    rownum++;
                    if( $(this).data("colname") == "itemnotes" )
                       notesrow = rownum;
                });
                if ( notesrow > 0 ) {
                    $('#cat_additem #itemst tbody tr td:nth-child(' + notesrow + ')').each(function() {
                        var newContent = $('<div/>').addClass('itemnotes').text( ppNoteText(this) );
                        $(this).empty().append(newContent);
                    });
                }
            }
            // #cat_additem #itemst is still server-side rendered, so its read-more can
            // stay inline on document.ready.
            $( "#cat_additem #itemst div.itemnotes" ).each(function( index ) {
                ppAddReadMore(this);
            });
            ppBindReadMore('#catalog_detail #holdings_table, #cat_additem #itemst');

            // Holdings enrichment must work on BOTH versions during the transition:
            //   22.11  -> #holdings_table is server-side rendered (rows present at ready)
            //   25.11  -> #holdings_table is API-driven (rows arrive via ajax / draw.dt)
            // Idempotent (marker-class guarded) so it is safe to run from both paths.
            var enrichPresseplusHoldings = function() {
                // 25.11 renders the public note straight into td.itemnotes, without the
                // div.itemnotes of 22.11 that the collapsed style applies to: add it
                $( "#catalog_detail #holdings_table td.itemnotes" ).each(function( index ) {
                    if ( $(this).children('div.itemnotes').length ) return;
                    var text = ppNoteText(this);
                    if ( !text.trim().length ) return;
                    $(this).empty().append( $('<div/>').addClass('itemnotes').text(text) );
                });
                $( "#catalog_detail #holdings_table div.itemnotes" ).each(function( index ) {
                    ppAddReadMore(this);
                });
                var holdingsTable = null;
                if ( $.fn.dataTable && $.fn.dataTable.isDataTable('#catalog_detail #holdings_table') ) {
                    holdingsTable = $('#catalog_detail #holdings_table').DataTable();
                }
                $( "#catalog_detail #holdings_table tbody tr" ).each(function( index ) {
                    var $row = $(this);
                    if ( $row.find('a.pp-enrich-link').length ) return;
                    // Server-side rendered rows expose the id as data-itemnumber; the
                    // API-driven table does not, so fall back to the DataTables row data.
                    var itemnumber = $row.data("itemnumber");
                    if ( !itemnumber && holdingsTable ) {
                        var rowData = holdingsTable.row(this).data();
                        if ( rowData ) itemnumber = rowData.item_id;
                    }
                    if ( !itemnumber ) return;
                    var href = '? .
                    sprintf q|/cgi-bin/koha/plugins/run.pl?class=%s&method=tool&toolaction=enrichItem&biblionumber=%s|, $self->{metadata}->{class}, ($biblionumber||'')
                    . q?&itemnumber=' + itemnumber;
                    $row.find('td.actions ul').append('<li><a class="dropdown-item pp-enrich-link" href="' + href + '"><i class="fa fa-book"></i> Anreichern mit Presseplus</a></li>');
                });
            };

            // 25.11: bind to draw.dt for the initial ajax load and every re-draw.
            // Delegate from document, not the table: build_items_table() destroys and
            // replaceWith()es the table node when filters toggle, which would drop a
            // handler bound directly to #holdings_table. draw.dt bubbles up.
            $(document)
                .off('draw.dt.presseplusHoldings')
                .on('draw.dt.presseplusHoldings', '#catalog_detail #holdings_table', enrichPresseplusHoldings);

            // 22.11: rows are already in the DOM at ready. On 25.11 this is a no-op on
            // the empty tbody; the draw.dt handler above does the work after ajax.
            enrichPresseplusHoldings();
        });
    </script>
    
    <script type="text/javascript">         
        var showPresseplusReadMore = function() {
            $( "#circ_circulation #issues-table .item-note-public,#circ_returns #checkedintable .item-note-public" ).each(function( index ) {
                if ( this.innerText.length > 0 && this.offsetWidth < this.scrollWidth ) {
                    var fullText = this.innerText;
                    $('<span class="circ-hlt"><a class="pplinkmore">Mehr lesen</a><br></span>').click( function( event ){
                        new BstrapModal('Inhalt',fullText,'').Show();
                    }).insertAfter(this);
                }
            });
        }
        
		 $('#circ_circulation #issues-table,#circ_returns #checkedintable')
			.off('init.dt', showPresseplusReadMore)
			.on('init.dt', showPresseplusReadMore);
    </script>
    ?;
    return $intranetJSadd;
}

sub intranet_catalog_biblio_enhancements_toolbar_button {
    my ( $self ) = @_;

    return unless $self->retrieve_data('can_be_grouped');

    # before get_template, which reads $self->{cgi} directly
    my $biblionumber = scalar $self->_cgi->param('biblionumber');
    $biblionumber = int($biblionumber) if ($biblionumber);

    my $template = $self->get_template({
        file => 'toolbar-button.tt'
    });

    $template->param(
        biblionumber => scalar $biblionumber
    );
    $template->output;
    # Don't exit here!
}

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->_cgi;

    unless ( $cgi->param('save') ) {
        my $template = $self->get_template({ file => 'configure.tt' });

        $template->param(
            apikey                            => $self->retrieve_data('apikey'),
            coversize                         => $self->retrieve_data('coversize'),
            can_be_grouped                    => $self->retrieve_data('can_be_grouped'),
            toc_image                         => $self->retrieve_data('toc_image'),
            default_itemtype                  => $self->retrieve_data('default_itemtype'),
            dbs_group                         => $self->retrieve_data('dbs_group'),
            itemtypes                         => scalar Koha::ItemTypes->search_with_localization,
            copy_defaults_framework           => $self->retrieve_data('copy_defaults_framework'),
            default_framework                 => $self->retrieve_data('default_framework'),
            frameworks                        => scalar Koha::BiblioFrameworks->search( {}, { order_by => ['frameworktext'] } ),
            attach_cover_to_biblio            => $self->retrieve_data('attach_cover_to_biblio'),
            opac_item_cover_view_with_content => $self->retrieve_data('opac_item_cover_view_with_content'),
            last_upgraded                     => $self->retrieve_data('last_upgraded'),
        );

        $self->output_html( $template->output() );
        exit;
    }
    $self->store_data(
        {
            apikey                            => scalar $cgi->param('apikey'),
            coversize                         => scalar $cgi->param('coversize'),
            can_be_grouped                    => scalar $cgi->param('can_be_grouped'),
            toc_image                         => scalar $cgi->param('toc_image'),
            default_itemtype                  => scalar $cgi->param('default_itemtype'),
            default_framework                 => scalar $cgi->param('default_framework'),
            copy_defaults_framework           => scalar $cgi->param('copy_defaults_framework'),
            attach_cover_to_biblio            => scalar $cgi->param('attach_cover_to_biblio'),
            dbs_group                         => scalar $cgi->param('dbs_group'),
            opac_item_cover_view_with_content => scalar $cgi->param('opac_item_cover_view_with_content'),
        }
    );
    $self->go_home();
    exit;
}

## This is the 'install' method. Any database tables or other setup that should
## be done when the plugin if first installed should be executed in this method.
## The installation method should always return true if the installation succeeded
## or false if it failed.
sub install() {
    my ( $self, $args ) = @_;

    #    my $table = $self->get_qualified_table_name('configuration');
    #
    #    return C4::Context->dbh->do( "
    #        CREATE TABLE IF NOT EXISTS $table (
    #            `apikey` VARCHAR( 255 ) NOT NULL DEFAULT ''
    #        ) ENGINE = INNODB;
    #    " );
}

## This is the 'upgrade' method. It will be triggered when a newer version of a
## plugin is installed over an existing older version of a plugin
sub upgrade {
    my ( $self, $args ) = @_;

    my $dt = dt_from_string();
    $self->store_data( { last_upgraded => $dt->ymd('-') . ' ' . $dt->hms(':') } );

    return 1;
}

## This method will be run just before the plugin files are deleted
## when a plugin is uninstalled. It is good practice to clean up
## after ourselves!
sub uninstall() {
    my ( $self, $args ) = @_;

    #    my $table = $self->get_qualified_table_name('configuration');
    #
    #    return C4::Context->dbh->do("DROP TABLE IF EXISTS $table");
}

sub tool_step1 {
    my ( $self, $args ) = @_;
    my $cgi = $self->_cgi;

    my $template = $self->get_template({ file => 'catalogue-ungrouped.tt' });

    $self->output_html( $template->output() );
    exit;
}

sub tool_step2 {
    my ( $self, $args ) = @_;
    my $cgi = $self->_cgi;

    my $template = $self->get_template({ file => 'catalogue-ungrouped.tt' });

    $template->param( plugin => $self );

    my $scrubber = C4::Scrubber->new();
    
    my $issn_ean = $scrubber->scrub(scalar $cgi->param('issn_ean') || ''); # FIXME Should be in the response, is that issn or ean?
    my $release_year = $scrubber->scrub(scalar $cgi->param('release_year') || '');
    my $release_issue = $scrubber->scrub(scalar $cgi->param('release_issue') || '');
    my $issn = $scrubber->scrub(scalar $cgi->param('issn') || '');
    my $ean = $scrubber->scrub(scalar $cgi->param('ean') || '');
    
    my $duplicateCheck = ($cgi->param('duplicateCheck') || 'yes');
    if ( $duplicateCheck eq 'yes' ) {
        $duplicateCheck = 1;
    } else {
        $duplicateCheck = 0;
    }
    
    my $release_code = $release_year . $release_issue;
    
    if ( $release_issue && $release_issue =~ /^\d{1,3}$/ ) {
        $release_code = $release_year . sprintf("%03d",$release_issue);
    }

    my ( @messages, @errors );
    my $biblionumber;
    my $duplicateCheckResult;
    try {
        my $presseplus_info = $self->retrieve_info( $issn_ean, $release_code );

        die "Not a valid issn/ean - release code couple\n"
            if $presseplus_info->{description} eq ""
                and $presseplus_info->{name} eq "";

        ($biblionumber,$duplicateCheckResult) = $self->build_biblio(
            {
                title            => $presseplus_info->{name},
                number           => $presseplus_info->{releaseCode},
                description      => $presseplus_info->{description},
                publication_date => $presseplus_info->{evt},
                table_of_content => $presseplus_info->{contentList},
                issn             => $issn,
                ean              => $ean,
                year             => $release_year,
                issue            => $release_issue
            },
            $duplicateCheck
        );

		if ( $biblionumber ) {
			my $item = $self->build_item({biblionumber => $biblionumber});

			push @messages, {
				code => 'success_on_retrieve_info',
			};
		}
		else {
			if ( $duplicateCheckResult ) {
                my @duplicateList = $duplicateCheckResult->as_list;
				push @errors, {
					code => 'duplicate_found',
					data => \@duplicateList
				};
			}
			
			$template->param(
				errors => \@errors,
				messages => \@messages,
				issn_ean => $scrubber->scrub(scalar $cgi->param('issn_ean') || ''),
				release_year => $scrubber->scrub(scalar $cgi->param('release_year') || ''),
				release_issue => $scrubber->scrub(scalar $cgi->param('release_issue') || ''),
				issn => $scrubber->scrub(scalar $cgi->param('issn') || ''),
                title => $scrubber->scrub(scalar $cgi->param('title') || ''),
				ean => $scrubber->scrub(scalar $cgi->param('ean') || '')
			);
		}
    } catch {
        push @errors, {
            code => 'error_on_retrieve_info',
            error => $_,
        };

        $template->param(errors => \@errors);

        $self->output_html( $template->output );
        exit;
    };

    try {
        my $image = $self->retrieve_cover_image( $issn_ean, $release_code );
        if ( $image ) {
            Koha::CoverImage->new(
                {
                    biblionumber => $biblionumber,
                    src_image => $image,
                    dont_scale => 1
                }
            )->store;
            push @messages, {
                code => 'success_on_retrieve_image',
            };
        } else {
            push @messages, {
                code => 'no_cover_image',
            };
        }
    } catch {
        push @errors, {
            code => 'error_on_retrieve_image',
            error => $_,
        };
    };

    if ( $self->retrieve_data('toc_image') ) {
        try {
            my $toc_image = $self->retrieve_toc_image( $issn_ean, $release_code );
            if ( $toc_image ) {
                Koha::CoverImage->new({ biblionumber => $biblionumber, src_image => $toc_image, dont_scale => 1 })->store;
                push @messages, {
                    code => 'success_on_retrieve_toc_image',
                };
            } else {
                push @messages, {
                    code => 'no_toc_image',
                };
            }
        } catch {
            push @errors, {
                code => 'error_on_retrieve_toc_image',
                error => $_,
            };
        };
    }

    $template->param(
        errors => \@errors,
        messages => \@messages,
        new_biblio => Koha::Biblios->find($biblionumber),
    );

    $self->output_html( $template->output() );
    exit;
}

sub enrichItem {
    my ($self, $args) = @_;
    
    my $scrubber = C4::Scrubber->new();

    my $cgi = $self->_cgi;
    my $template = $self->get_template({
        file => 'catalogue.tt'
    });
    my @errors;
    my @messages;
    
    # The biblio we're working with
    my $biblionumber = $cgi->param('biblionumber');
    $biblionumber    = int($biblionumber);
    my $biblio       = Koha::Biblios->find( $biblionumber );
    my $biblioitem   = Koha::Biblioitems->find( { biblionumber => $biblionumber } );
    die "no biblio for biblionumber=$biblionumber" unless $biblio; # FIXME handle that gracefully
    
    my $itemnumber   = $cgi->param('itemnumber');
    $itemnumber      = int($itemnumber);
    my $item         = Koha::Items->find($itemnumber);
    die "no item for itemnumber=$itemnumber" unless $item; # FIXME handle that gracefully
    
    my $serial_item  = Koha::Serial::Items->find( { itemnumber => $itemnumber } );
    my $serial;
    if ( $serial_item ) {
        $serial = Koha::Serials->find($serial_item->serialid);
    }
    # try to identify the year and the issuenumber
    my $issueyear = $self->_cgi->param('release_year');
    $issueyear    = int($issueyear);
    my $issuenumber = $self->_cgi->param('release_issue');
    $issuenumber  = int($issuenumber);
    
    if ( !$issueyear || !$issuenumber || ($issueyear && $issueyear !~ /^2[0-9]{3}$/) || ($issuenumber && $issuenumber !~ /^[0-9]{1,3}$/) ) {
        my $enumchron = $item->enumchron;
        my $dateaccessioned = $item->dateaccessioned;

        $enumchron =~ s/[012]?[0-9]\.[01]?[0-9]\.20[0-9]{2}//;
        
        # Next, if not found, try to find a four digit year in the enumchron value of the item
        if ( !$issueyear && $enumchron =~ /(20[0-9]{2})/ ) {
            $issueyear = $1;
            $enumchron =~ s/20[0-9]{2}//;
        }
        # If not found, use a possible availabe accession date
        if ( !$issueyear && $dateaccessioned =~ /^([0-9]{4})/  ) {
            $issueyear = $1;
        }
        
        # First try to get the year from a serial item if available
        if ( !$issueyear && $serial ) {
            if ( $serial->publisheddate && $serial->publisheddate =~ /^([0-9]{4})/ ) {
                $issueyear = $1;
            }
            if ( !$issueyear && $serial->planneddate && $serial->planneddate =~ /^([0-9]{4})/ ) {
                $issueyear = $1;
            }
        }
        
        # If not found, try to find a two digit year in the enumchron value
        if ( !$issueyear && $enumchron =~  /([123456][0-9])/ ) {
            $issueyear = $1;
            $enumchron =~ s/[123456][0-9]//;
        }
        
        # Now try to parse the issuenumber
        if ( !$issuenumber && $enumchron =~  /([0-9]+)/ ) {
            $issuenumber = $1 + 0;
            $issuenumber = sprintf("%03d",$issuenumber);
        }
    }
    
    $template->param(
        plugin => $self,
        biblio => $biblio,
        biblioitem => $biblioitem,
        item => $item,
        issueyear => $issueyear,
        issuenumber => $issuenumber,
        apikey => $self->retrieve_data('apikey'),
        enrichItem => 1,
        toolaction => $scrubber->scrub(scalar $cgi->param('toolaction') || ''),
        C4::Search::enabled_staff_search_views,
    );

    if ( $issueyear && $issuenumber && $issueyear =~ /^2[0-9]{3}$/ && $issuenumber =~ /^[0-9]{1,3}$/ ) {
        my $ean = $scrubber->scrub(scalar $self->_cgi->param('ean') || '');
        $ean = $biblioitem->ean if (!$ean);
        my $issn = $scrubber->scrub(scalar $self->_cgi->param('issn') || '');
        $issn = $biblioitem->issn if (!$issn);
        
        my $release_code = $issueyear . $issuenumber;
        
        if ( $issueyear && $issuenumber =~ /^\d{1,3}$/ ) {
            $release_code = $issueyear . sprintf("%03d",$issuenumber);
        }

        my $presseplus_info;
        my $issn_ean;
        
       try {
            if ( $ean ) {
                $presseplus_info = $self->retrieve_info( $ean, $release_code );
                $issn_ean = $ean;
            }
            if ( $issn && (!$presseplus_info || ($presseplus_info->{description} eq "" and $presseplus_info->{name} eq "" ) ) ) {
                $presseplus_info = $self->retrieve_info( $issn, $release_code );
                $issn_ean = $issn;
            }
            die "Keine gültige ISSN/EAN oder Heftnummer für die Presseplus-Abfrage. Die Angaben konnten bei Presseplus nicht ermitteln werden.\n"
                if ( !$presseplus_info || (!$presseplus_info->{description} and !$presseplus_info->{name}) );

            push @messages, {
                code => 'success_on_retrieve_info',
            };
        } catch {
            push @errors, {
                code => 'error_on_retrieve_info',
                error => $_,
            };
        };
        
        
        if ( $presseplus_info && ($presseplus_info->{description} or $presseplus_info->{name}) )
        {

            my $logged_in_user = Koha::Patrons->find( C4::Context->userenv->{number} );
            
            my $upd_issuenumber;
            if ( $issuenumber && $issueyear ) {
                $upd_issuenumber = $issuenumber . '/' . $issueyear;
                if ( $issuenumber =~ /^\d{1,3}$/ ) {
                    $upd_issuenumber = sprintf("%d",$issuenumber) . '/' . $issueyear;
                }
            }
            
            my $table_of_content = $presseplus_info->{contentList};
            my $itemnotes;
            if ( $table_of_content && scalar(@$table_of_content) ) {
                $itemnotes = join "\n", map { sprintf "%s - %s", $_->{headline}, $_->{content}} @$table_of_content;
            }
                
            my $changed = 0;
            if ( !($item->homebranch) ) {
                $item->homebranch($logged_in_user->branchcode);
                $changed++;
            }
            if ( !($item->holdingbranch) ) {
                $item->holdingbranch($logged_in_user->branchcode);
                $changed++;
            }
            if ( !($item->itype) && $self->default_itemtype) {
                $item->itype($self->default_itemtype);
                $changed++;
            }
            if ( !($item->coded_location_qualifier) && $self->default_dbs_group ) {
                $item->coded_location_qualifier($self->default_dbs_group);
                $changed++;
            }
            if ( !($item->enumchron) && $upd_issuenumber ) {
                $item->enumchron($upd_issuenumber);
                $changed++;
            }
            if ( $itemnotes ) {
                $item->itemnotes($itemnotes);
                $changed++;
            }
            $item->store if ($changed);
            
            # The images have to be retrieved before the existing ones are dropped:
            # an empty or failing Presseplus response must not leave the item
            # without the cover it had.
            my ( $image, $toc_image );
            my ( $image_failed, $toc_image_failed );

            try {
                $image = $self->retrieve_cover_image( $issn_ean, $release_code );
            } catch {
                $image_failed = 1;
                push @errors, {
                    code => 'error_on_retrieve_image',
                    error => $_,
                };
            };

            if ( $self->retrieve_data('toc_image') ) {
                try {
                    $toc_image = $self->retrieve_toc_image( $issn_ean, $release_code );
                } catch {
                    $toc_image_failed = 1;
                    push @errors, {
                        code => 'error_on_retrieve_toc_image',
                        error => $_,
                    };
                };
            }

            $item->cover_images->delete if ( $image || $toc_image );

            my $attach_to_biblio =
                   $image
                && $self->retrieve_data('attach_cover_to_biblio')
                && $self->claim_biblio_cover( $item, $self->issue_sort_key( $issueyear, $issuenumber ) );

            if ( $image ) {
                Koha::CoverImage->new(
                    {
                        itemnumber => $item->itemnumber,
                        (
                            $attach_to_biblio
                            ? ( biblionumber => $item->biblionumber )
                            : ()
                        ),
                        src_image => $image,
                        dont_scale => 1
                    }
                )->store;
                push @messages, {
                    code => 'success_on_retrieve_image',
                };
            }
            elsif ( !$image_failed ) {
                push @messages, {
                    code => 'no_cover_image',
                };
            }

            if ( $self->retrieve_data('toc_image') ) {
                if ( $toc_image ) {
                    Koha::CoverImage->new(
                        {
                                itemnumber => $item->itemnumber,
                                src_image => $toc_image,
                                dont_scale => 1
                        }
                    )->store;
                    push @messages, {
                        code => 'success_on_retrieve_toc_image',
                    };
                }
                elsif ( !$toc_image_failed ) {
                    push @messages, {
                        code => 'no_toc_image',
                    };
                }
            }

            $template->param(
                updated_item => $item,
            );
        }
    } else {
        push @errors, {
            code => 'error_on_retrieve_info',
            error => "Keine gültige ISSN/EAN oder Heftnummer für die Presseplus-Abfrage. Die Angaben konnten bei Presseplus nicht ermitteln werden.\n",
        };
    }
    $template->param(
		messages => \@messages,
		errors => \@errors
	);

    $self->output_html( $template->output );
    exit;
}

sub catalogue {
    my ($self, $args) = @_;

    my $scrubber = C4::Scrubber->new();
    
    my $cgi = $self->_cgi;
    my $template = $self->get_template({
        file => 'catalogue.tt'
    });

    # The biblio we're working with
    my $biblionumber = $self->_cgi->param('biblionumber');
    $biblionumber = int($biblionumber) if ($biblionumber);
    
    my $biblio = Koha::Biblios->find( $biblionumber );
    my $biblioitem = Koha::Biblioitems->find( { biblionumber => $biblionumber } );
    die "no biblio for biblionumber=$biblionumber" unless $biblio; # FIXME handle that gracefully

    $template->param(
        plugin => $self,
        biblio => $biblio,
        biblioitem => $biblioitem,
        apikey => $self->retrieve_data('apikey'),
        toolaction => $scrubber->scrub(scalar $cgi->param('toolaction') || ''),
        C4::Search::enabled_staff_search_views,
    );

    my ( @messages, @errors );
    if ( $cgi->param('submitted') ) {

        my $issn_ean = $scrubber->scrub(scalar $cgi->param('issn_ean') || '' ); 
        my $release_year = $scrubber->scrub(scalar $cgi->param('release_year') || '');
        my $release_issue = $scrubber->scrub(scalar $cgi->param('release_issue') || '');
        my $issn = $scrubber->scrub(scalar $cgi->param('issn') || '');
        my $ean = $scrubber->scrub(scalar $cgi->param('ean') || '');
        
        my $issuenumber;
        if ( $release_issue && $release_year ) {
            $issuenumber = $release_issue . '/' . $release_year;
            if ( $release_issue =~ /^\d{1,3}$/ ) {
                $issuenumber = sprintf("%d",$release_issue) . '/' . $release_year;
            }
        }
        
        my $release_code = $release_year . $release_issue;
        
        if ( $release_issue && $release_issue =~ /^\d{1,3}$/ ) {
            $release_code = $release_year . sprintf("%03d",$release_issue);
        }

        my $item;
        try {
            my $presseplus_info = $self->retrieve_info( $issn_ean, $release_code );

            die "Keine gültige ISSN/EAN - Release Code Kombination für Presseplus. Die Angaben konnten bei Presseplus nicht ermitteln werden.\n"
                if $presseplus_info->{description} eq ""
                    and $presseplus_info->{name} eq "";

            $item = $self->build_item({ biblionumber => $biblionumber, 
                                        table_of_content => $presseplus_info->{contentList},
                                        issuenumber => $issuenumber
                                      });
            push @messages, {
                code => 'success_on_retrieve_info',
            };
        } catch {
            push @errors, {
                code => 'error_on_retrieve_info',
                error => $_,
            };

            $template->param(errors => \@errors);

            $self->output_html( $template->output );
            exit;
        };

        try {
            my $image = $self->retrieve_cover_image( $issn_ean, $release_code );
            if ( $image ) {
                my $attach_to_biblio =
                       $self->retrieve_data('attach_cover_to_biblio')
                    && $self->claim_biblio_cover( $item, $self->issue_sort_key( $release_year, $release_issue ) );
                Koha::CoverImage->new(
                    {
                        itemnumber => $item->itemnumber,
                        (
                            $attach_to_biblio
                            ? ( biblionumber => $item->biblionumber )
                            : ()
                        ),
                        src_image => $image,
                        dont_scale => 1
                    }
                )->store;
                push @messages, {
                    code => 'success_on_retrieve_image',
                };
            } else {
                push @messages, {
                    code => 'no_cover_image',
                };
            }
        } catch {
            push @errors, {
                code => 'error_on_retrieve_image',
                error => $_,
            };
        };

        if ( $self->retrieve_data('toc_image') ) {
            try {
                my $toc_image = $self->retrieve_toc_image( $issn_ean, $release_code );
                if ( $toc_image ) {
                    Koha::CoverImage->new({ itemnumber => $item->itemnumber, src_image => $toc_image, dont_scale => 1 })->store;
                    push @messages, {
                        code => 'success_on_retrieve_toc_image',
                    };
                } else {
                    push @messages, {
                        code => 'no_toc_image',
                    };
                }
            } catch {
                push @errors, {
                    code => 'error_on_retrieve_toc_image',
                    error => $_,
                };
            };
        }

        $template->param(
            error => \@errors,
            messages => \@messages,
            new_item => $item,
        );
    }

    $self->output_html( $template->output );
    exit;
}

sub getFirstApiKey {
    my $self = shift; 
    my $apikey = $self->retrieve_data('apikey');
    
    if ( $apikey ) {
        my @apikeys = $self->getApiKeys();
        $apikey = $apikeys[0];
    }
    
    return $apikey;
}

sub getApiKeys {
    my $self = shift; 
    my $apikey = $self->retrieve_data('apikey');
    my @apikeys;
    
    if ( $apikey ) {
        @apikeys = split(/\|/,$apikey);
        for (my $i=0;$i<=$#apikeys;$i++) {
            $apikeys[$i] =~ s/(^\s+|\s+$)//g;
        }
    }
    return @apikeys;
}

sub issue_sort_key {
    my ( $self, $year, $issue ) = @_;

    return 0 unless ( $year && $year =~ /^[0-9]{4}$/ );
    $issue = 0 unless ( $issue && $issue =~ /^[0-9]{1,3}$/ );

    return $year * 1000 + $issue;
}

sub issue_sort_key_for_item {
    my ( $self, $item ) = @_;

    my $enumchron = $item ? ( $item->enumchron // '' ) : '';
    return 0 unless ( $enumchron =~ m{^\s*([0-9]{1,3})\s*/\s*([0-9]{4})\s*$} );

    return $self->issue_sort_key( $2, $1 );
}

# A title record shows a single cover, and the interfaces that have to pick one
# from the set do not order it: catalogue/image.pl and opac/opac-image.pl take
# whatever row the database hands back first. The newest issue therefore only
# wins reliably if it is the only issue linked to the title, so reduce the set
# to one on every enrichment - including the ones this plugin linked before.
# Images attached by hand (those without an itemnumber) are left alone: they
# would be reachable from nowhere with their biblionumber gone.
sub claim_biblio_cover {
    my ( $self, $item, $issue_key ) = @_;

    my @linked = grep { $_->itemnumber && $_->itemnumber != $item->itemnumber }
        Koha::CoverImages->search( { biblionumber => $item->biblionumber } )->as_list;

    # The newest issue already linked to the title, if any beats the one we are
    # enriching.
    my ( $newest, $newest_key ) = ( undef, $issue_key );
    for my $cover_image ( @linked ) {
        my $key = $self->issue_sort_key_for_item( Koha::Items->find( $cover_image->itemnumber ) );
        ( $newest, $newest_key ) = ( $cover_image, $key ) if ( $key > $newest_key );
    }

    # Unlink the superseded issues even when the cover being stored is not the
    # one that wins: only the title link goes, the image stays on its own issue.
    for my $cover_image ( @linked ) {
        next if ( $newest && $cover_image->imagenumber == $newest->imagenumber );
        $cover_image->biblionumber(undef)->store;
    }

    return $newest ? 0 : 1;
}

sub retrieve_toc_image {
    my ( $self, $issn_ean, $release_code ) = @_;

    my $req;
    my $apikey = $self->getFirstApiKey(); 
    if ( $apikey ) {
        $req = HTTP::Request->new(
            GET => sprintf 'https://contents.presseplus.eu/%s/%s/%s?Auth=%s',
            $self->retrieve_data('coversize') || 'original', $issn_ean, $release_code, $apikey
        );
    } else {
        $req = HTTP::Request->new(
            GET => sprintf 'https://contents.presseplus.eu/%s/%s/%s',
            $self->retrieve_data('coversize') || 'original', $issn_ean, $release_code
        );
    }
    my $res = LWP::UserAgent->new->request($req);

    return if $res->code == 404;

    unless ( $res->is_success ) {
        die sprintf "Cannot retrieve toc image: %s (%s)", $res->msg, $res->code;
    }

    return GD::Image->new( $res->content );
}

sub retrieve_cover_image {
    my ( $self, $issn_ean, $release_code ) = @_;

    my $req;
    my $apikey = $self->getFirstApiKey(); 
    if ( $apikey ) {
        $req = HTTP::Request->new(
            GET => sprintf 'https://cover.presseplus.eu/%s/%s/%s?Auth=%s',
            $self->retrieve_data('coversize') || 'original', $issn_ean, $release_code, $apikey
        );
    } else {
        $req = HTTP::Request->new(
            GET => sprintf 'https://cover.presseplus.eu/%s/%s/%s',
            $self->retrieve_data('coversize') || 'original', $issn_ean, $release_code
        );
    }

    my $res = LWP::UserAgent->new->request($req);

    return if $res->code == 404;

    unless ( $res->is_success ) {
        die sprintf "Cannot retrieve cover image: %s (%s)", $res->msg, $res->code;
    }

    return GD::Image->new( $res->content );
}

sub retrieve_info {
    my ( $self, $issn_ean, $release_code ) = @_;

    my $req;
    my $apikey = $self->getFirstApiKey(); 
    if ( $apikey ) {
        $req = HTTP::Request->new(GET => sprintf 'https://service.presseplus.de/contentText/%s/%s?Auth=%s', $issn_ean, $release_code, $apikey);
    } else {
        $req = HTTP::Request->new(GET => sprintf 'https://service.presseplus.de/contentText/%s/%s', $issn_ean, $release_code);
    }
    
    my $res = LWP::UserAgent->new->request($req);

    unless ( $res->is_success ) {
        die sprintf "Cannot retrieve info: %s (%s)", $res->msg, $res->code;
    }

    return decode_json( $res->content );
}

sub get_journal_list {
    my ( $self, $issn_ean, $release_code ) = @_;
    my $req;
    my $journalList = [];
    my $checkList = {};
    my $cache     = Koha::Cache::Memory::Lite->get_instance();
    
    my $cache_key = 'plugin:presseplus:lsttime';
    my $time = $cache->get($cache_key);
    if ($time && (time - $time) < 3600 ) {
        $cache_key = 'plugin:presseplus:journals';
        $journalList = $cache->get($cache_key);
        return ($journalList);
    }
    
    my @apikeys = $self->getApiKeys();
    foreach my $apikey( @apikeys ) {
    
        my $nextPortion = 1;
        my $portionSize = 50;
        
        while ( $nextPortion ) {
            $req = HTTP::Request->new(GET => sprintf('https://service.presseplus.de/api/OnlineCatalog/List/%s/productName/asc/%d/%d', $apikey, $nextPortion, $portionSize));
            my $res = LWP::UserAgent->new->request($req);
            
            my $continue = 0;
            if ( $res->is_success ) { 
                my $journals = decode_json( $res->content );
                if ( scalar(@$journals) > 0 ) {
                    foreach my $journal(@$journals) {
                        my $checkkey = $journal->{productName} || '';
                        $checkkey .= $journal->{issn} || '';
                        $checkkey .= $journal->{ean} || '';
                        
                        next if exists( $checkList->{$checkkey} );
                        $checkList->{$checkkey} = 1;
                        
                        my $journalAdd = {
                                             name            => $journal->{productName},
                                             issn            => $journal->{issn},
                                             ean             => $journal->{ean},
                                             nextReleaseCode => $journal->{releaseCode},
                                             nextReleaseDate => '',
                                             nextRelease     => $journal->{release},
                                         };
                        if ( $journal->{evt} ) {
                            my $dt = dt_from_string($journal->{evt},'iso');
                            $journalAdd->{nextReleaseDate} = output_pref( { dt => $dt, dateonly => 1 } );
                        }
                        if ( $journal->{release} =~ /^([^\/]+)\/([^\/]{4})$/ ) {
                            $journalAdd->{nextReleaseYear} = $2;
                            $journalAdd->{nextReleaseIssue} = $1;
                        }
                        
                        push(@$journalList,$journalAdd);
                    }
                    $nextPortion++;
                    $continue++;
                }
            }
            
            $nextPortion = 0 if ( $nextPortion > 100 || !$continue);
        }
    }
    
    if ( scalar(@$journalList) > 0 ) {
        $journalList = [ sort { lc($a->{name}) cmp lc($b->{name}) } @$journalList ];

        $cache_key = 'plugin:presseplus:lsttime';
        $cache->set( $cache_key, time );
        $cache_key = 'plugin:presseplus:journals';
        $cache->set( $cache_key, $journalList );
    }
    
    return $journalList;
}

sub build_biblio {
    my ( $self, $info, $doDuplicateCheck ) = @_;

    my $title            = $info->{title};
    my $number           = $info->{number};
    my $description      = $info->{description};
    my $publication_date = $info->{publication_date};
    my $table_of_content = $info->{table_of_content};
    my $issn             = $info->{issn};
    my $ean              = $info->{ean};
    my $year             = $info->{year};
    my $issue            = $info->{issue};

    if ( $issue && $year ) {
        $number = $issue . '/' . $year;
        if ( $issue =~ /^\d{1,3}$/ ) {
            $number = sprintf("%d",$issue) . '/' . $year;
        }
    }

    $publication_date =~ s|^(\d{4}-\d{2}-\d{2}).*$|$1|; # FIXME other format needed?

    # 245$a = BRAVO
    #    $n = 2018017
    #    $p = "Größte Jugendzeitschrift"

    my $record = MARC::Record->new;
    C4::Charset::SetMarcUnicodeFlag( $record, C4::Context->preference("marcflavour") );
    if ( $self->copy_defaults_framework ) {
		my $copyFramework = $self->copy_defaults_framework;
		if ( $copyFramework eq 'default' ) {
			$copyFramework = '';
		}
		$self->_fill_record_with_default_values($copyFramework,$record);
	}
	
	my $now = DateTime->now;
	
	my $marcorgcode = C4::Context->preference('MARCOrgCode');
	my $userenv = C4::Context->userenv;
	if ( $userenv && $userenv->{'branch'} ) {
		my $library = Koha::Libraries->find( $userenv->{'branch'} );
		# userenv's library could not exist because of a trick in misc/commit_file.pl (see FIXME and set_userenv statement)
		$marcorgcode = $library ? $library->get_effective_marcorgcode : $marcorgcode;
	}
	if (! $record->field('003') ) {
		$record->insert_fields_ordered(MARC::Field->new('003', $marcorgcode)) if ($marcorgcode);
	}
	if (! $record->field('005') ) {
		$record->insert_fields_ordered( MARC::Field->new("005", sprintf("%04d",$now->year) . sprintf("%02d",$now->month) . sprintf("%02d",$now->day) . sprintf("%02d",$now->hour) . sprintf("%02d",$now->minute) . sprintf("%02d",$now->second) . '.0' ));
	}

    if ( $issn ) {
        $record->append_fields(
            MARC::Field->new('022', ' ', ' ', 'a' => $issn)
        );
    }
    if ( $ean ) {
        $record->append_fields(
            MARC::Field->new('024', '3', ' ', 'a' => $ean)
        );
    }
    
    my $searchValues = {};
    my @fieldValues;
    
    if ( $title ) {
		$searchValues->{title} = $title;
		push @fieldValues, 'a' => $title;
	}
	if ( $number ) {
		$searchValues->{part_number} = $number;
		push @fieldValues, 'n' => $number;
	}
	if ( $description ) {
		$searchValues->{part_name} = $description;
		push @fieldValues, 'p' => $description;
	}

    $record->append_fields(
        MARC::Field->new(
            '245', '0', '0', @fieldValues
        )
    );
    
    if ( $publication_date && $publication_date =~ /^\d{4}-\d{2}-\d{2}$/ ) {
        eval {
            my $pubdate = output_pref({ str => $publication_date, dateonly => 1 });
            $record->append_fields( MARC::Field->new( '260', '0', '0', 'c' => $pubdate ) );
        };
    }
    
    
    for my $toc (@{$table_of_content}) {
        $record->append_fields(
            MARC::Field->new(
                '505', '0', '',
                # FIXME in a or t?
                #'a' => sprintf ("%s - %s", $toc->{headline}, $toc->{content}),
                't' => sprintf ("%s - %s", $toc->{headline}, $toc->{content}),
            ) );    # FIXME How to display "headline - content"?
    }

    $record->append_fields(
        MARC::Field->new( '942', '0', '0', 'c' => $self->default_itemtype ) );

	if ( $doDuplicateCheck ) {
		my $duplicateCheckResult = Koha::Biblios->search( $searchValues );
		
		if ( $duplicateCheckResult->count ) {
			return (undef,$duplicateCheckResult);
		}
	}
    my ( $biblionumber ) = C4::Biblio::AddBiblio($record, $self->default_framework);
    return ($biblionumber, undef);
}

sub build_item {
    my ( $self, $info ) = @_;

    my $biblionumber = $info->{biblionumber};
    my $table_of_content = $info->{table_of_content} || [];
    my $issuenumber = $info->{issuenumber} || '';

    my $logged_in_user = Koha::Patrons->find( C4::Context->userenv->{number} );

    return Koha::Item->new(
        {
            biblionumber             => $biblionumber,
            barcode                  => undef,                         # FIXME No barcode?
            homebranch               => $logged_in_user->branchcode,
            holdingbranch            => $logged_in_user->branchcode,
            itype                    => $self->default_itemtype,
            coded_location_qualifier => $self->default_dbs_group,
            (
                @$table_of_content
                ? (itemnotes => join "\n", map { sprintf "%s - %s", $_->{headline}, $_->{content}} @$table_of_content)
                : ()
            ),
            (
                $issuenumber ? (enumchron => $issuenumber): ()
            ),

            # FIXME notforloan status? Otherwise it's "available"
        }
    )->store;
}

sub default_itemtype {
    my ($self) = @_;

    return $self->retrieve_data('default_itemtype')
      || Koha::ItemTypes->search->next->itemtype;
}

sub default_dbs_group {
    my ($self) = @_;

    return $self->retrieve_data('dbs_group')
      || 'F_B_P';
}

sub default_framework {
    my ($self) = @_;

    return $self->retrieve_data('default_framework') || '';
}

sub copy_defaults_framework {
    my ($self) = @_;

    return $self->retrieve_data('copy_defaults_framework') || '';
}

sub api_routes {
    my ( $self, $args ) = @_;

    my $spec_dir = $self->mbf_dir();

    my $schema = JSON::Validator::Schema::OpenAPIv2->new;
    my $spec = $schema->resolve($spec_dir . '/openapi.yaml');

    return $self->_convert_refs_to_absolute($spec->data->{'paths'}, 'file://' . $spec_dir . '/');
}

sub static_routes {
    my ( $self, $args ) = @_;

    my $spec_str = $self->mbf_read('staticapi.json');
    my $spec     = decode_json($spec_str);

    return $spec;
}


sub api_namespace {
    my ($self) = @_;

    return 'presseplus';
}

sub _convert_refs_to_absolute {
    my ( $self, $hashref, $path_prefix ) = @_;

    foreach my $key (keys %{ $hashref }) {
        if ($key eq '$ref') {
            if ($hashref->{$key} =~ /^(\.\/)?openapi/) {
                $hashref->{$key} = $path_prefix . $hashref->{$key};
            }
        } elsif (ref $hashref->{$key} eq 'HASH' ) {
            $hashref->{$key} = $self->_convert_refs_to_absolute($hashref->{$key}, $path_prefix);
        } elsif (ref($hashref->{$key}) eq 'ARRAY') {
            $hashref->{$key} = $self->_convert_array_refs_to_absolute($hashref->{$key}, $path_prefix);
        }
    }
    return $hashref;
}

sub _convert_array_refs_to_absolute {
    my ( $self, $arrayref, $path_prefix ) = @_;

    my @res;
    foreach my $item (@{ $arrayref }) {
        if (ref($item) eq 'HASH') {
            $item = $self->_convert_refs_to_absolute($item, $path_prefix);
        } elsif (ref($item) eq 'ARRAY') {
            $item = $self->_convert_array_refs_to_absolute($item, $path_prefix);
        }
        push @res, $item;
    }
    return \@res;
}

sub _fill_record_with_default_values {
    my ( $self, $framework, $record ) = @_;
    
    # get today date & replace YYYY, MM, DD if provided in the default value
    my ( $year, $month, $day ) = Today();
    my $ldyear = substr($year, -2); # last 2 digits of yeard
    $month = sprintf( "%02d", $month );
    $day   = sprintf( "%02d", $day );

    my $tagslib = C4::Biblio::GetMarcStructure( 1, $framework, { unsafe => 1 } );
    if ($tagslib) {
        my ($itemfield) =
          C4::Biblio::GetMarcFromKohaField( 'items.itemnumber' );
        for my $tag ( sort keys %$tagslib ) {
            next unless $tag;
            next if $tag == $itemfield;
            for my $subfield ( sort keys %{ $tagslib->{$tag} } ) {
                next if C4::Biblio::IsMarcStructureInternal($tagslib->{$tag}{$subfield});

                my $defaultvalue = $tagslib->{$tag}{$subfield}{defaultvalue};
                if ( defined $defaultvalue and $defaultvalue ne '' ) {
                
                    $defaultvalue =~ s/YYYY/$year/g;
                    $defaultvalue =~ s/YY/$ldyear/g;
                    $defaultvalue =~ s/MM/$month/g;
                    $defaultvalue =~ s/DD/$day/g;
                    
                    if ($tag eq '000' ) {
						$record->leader($defaultvalue);
					}
					else {
						my @fields = $record->field($tag);
						if (@fields) {
							for my $field (@fields) {
								if ( $field->is_control_field ) {
									$field->update($defaultvalue) if not defined $field->data;
								}
								elsif ( not defined $field->subfield($subfield) ) {
									$field->add_subfields(
										$subfield => $defaultvalue );
								}
							}
						}
						else {
							if ( $tag < 10 ) { # is_control_field
								$record->insert_fields_ordered(
									MARC::Field->new(
										$tag, $defaultvalue
									)
								);
							}
							else {
								$record->insert_fields_ordered(
									MARC::Field->new(
										$tag, '', '', $subfield => $defaultvalue
									)
								);
							}
						}
					}
                }
            }
        }
    }
}


1;
