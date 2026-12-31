<?php
/**
 * Copyright 2010 Cyrille Mahieux
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and limitations
 * under the License.
 *
 * ><)))°> ><)))°> ><)))°> ><)))°> ><)))°> ><)))°> ><)))°> ><)))°> ><)))°>
 *
 * Live Stats top style
 *
 * @author Cyrille Mahieux : elijaa(at)free.fr
 * @since 12/04/2010
 */
# Require
require_once 'Library/Bootstrap.php';

# Initializing requests
$request = (isset($_REQUEST['request_command'])) ? $_REQUEST['request_command'] : null;

# Stat of a particular cluster
if (isset($_REQUEST['cluster']) && ($_REQUEST['cluster'] != null)) {
    $cluster = $_REQUEST['cluster'];
} else {
    # Getting default cluster
    $clusters = array_keys($_ini->get('servers'));
    $cluster = isset($clusters[0]) ? $clusters[0] : null;
    $_REQUEST['cluster'] = $cluster;
}

# Resolve the storage directory afresh and require the exact local path.
clearstatcache(true);

$application_directory = realpath(dirname(__FILE__));
if ($application_directory === false) {
    header('HTTP/1.1 500 Internal Server Error');
    exit('The application directory is unavailable.');
}

$temp_path = $application_directory . DIRECTORY_SEPARATOR . 'Temp';
$temp_directory = realpath($temp_path);

if (is_link($temp_path)
    || $temp_directory === false
    || $temp_directory !== $temp_path
    || !is_dir($temp_directory)
    || !is_readable($temp_directory)
    || !is_writable($temp_directory)
) {
    header('HTTP/1.1 500 Internal Server Error');
    exit('The live stats temporary directory is unavailable.');
}

$temp_directory .= DIRECTORY_SEPARATOR;

# Hashing cluster
$hash = md5($_REQUEST['cluster']);

# Cookie @FIXME not a perfect method
if (! isset($_COOKIE['live_stats_id' . $hash])) {
    # Clean only live stats dump files inside the temporary directory
    $files = scandir($temp_directory);
    if ($files !== false) {
        foreach ($files as $file) {
            if (!preg_match('/\Alive_stats\.[0-9]{1,20}[a-f0-9]{32}\z/', $file)) {
                continue;
            }

            $path = $temp_directory . $file;
            if (is_link($path) || !is_file($path)) {
                continue;
            }

            $stats = @stat($path);
            if (isset($stats['mtime'])
                && $stats['mtime'] < (time() - 60 * 60 * 24)
            ) {
                @unlink($path);
            }
        }
    }

    # Generating unique id
    $live_stats_id = rand() . $hash;

    # Cookie
    setcookie('live_stats_id' . $hash, $live_stats_id, time() + 60 * 60 * 24);
} else {
    # Validate the identifier before using it in a file path
    $live_stats_id = $_COOKIE['live_stats_id' . $hash];
    if (!is_string($live_stats_id)
        || !preg_match('/\A[0-9]{1,20}' . $hash . '\z/', $live_stats_id)
    ) {
        header('HTTP/1.1 400 Bad Request');
        exit('Invalid live stats identifier.');
    }
}

# Live stats dump file
$file_path = $temp_directory . 'live_stats.' . $live_stats_id;

function liveStatsFailure($message)
{
    header('HTTP/1.1 500 Internal Server Error');
    exit($message);
}

function liveStatsWrite($path, $data)
{
    $json = json_encode($data);
    if ($json === false) {
        liveStatsFailure('Could not encode live stats.');
    }
    if (strlen($json) > 8 * 1024 * 1024) {
        liveStatsFailure('The live stats dump exceeds the supported size.');
    }

    # Create a new file rather than opening the destination for writing.
    $temporary = tempnam(dirname($path), '.live_stats-');
    if ($temporary === false) {
        liveStatsFailure('Could not create a live stats dump.');
    }

    # tempnam() can fall back to the system temporary directory.
    if (realpath(dirname($temporary)) !== realpath(dirname($path))) {
        @unlink($temporary);
        liveStatsFailure('Could not create a live stats dump.');
    }

    $written = file_put_contents($temporary, $json);
    if ($written !== strlen($json)) {
        @unlink($temporary);
        liveStatsFailure('Could not write live stats.');
    }

    # On POSIX, rename replaces a destination symlink itself;
    # it does not write through the link to its target.
    if (!@rename($temporary, $path)) {
        @unlink($temporary);
        liveStatsFailure('Could not save live stats.');
    }
}

function liveStatsRead($path)
{
    clearstatcache(true, $path);

    if (is_link($path) || !is_file($path)) {
        header('HTTP/1.1 409 Conflict');
        exit('Live stats are unavailable. Reload the live stats page.');
    }

    $maximum_size = 8 * 1024 * 1024;
    $contents = @file_get_contents($path, false, null, 0, $maximum_size + 1);
    if ($contents === false) {
        liveStatsFailure('Could not read live stats.');
    }
    if (strlen($contents) > $maximum_size) {
        header('HTTP/1.1 409 Conflict');
        exit('The live stats dump exceeds the supported size.');
    }

    $data = json_decode($contents, true);
    if (json_last_error() !== JSON_ERROR_NONE || !is_array($data)) {
        header('HTTP/1.1 409 Conflict');
        exit('Live stats are invalid. Reload the live stats page.');
    }

    return $data;
}

# Display by request type
switch ($request) {
    # Ajax ask : stats
    case 'live_stats' :
        # Opening old stats dump
        $previous = liveStatsRead($file_path);

        # Initializing variables
        $actual = array();
        $stats = array();
        $time = 0;

        # Requesting stats for each server
        foreach ($_ini->cluster($cluster) as $name => $server) {
            # Start query time calculation
            $time = microtime(true);

            # Asking server for stats
            $actual[$name] = Library_Command_Factory::instance('stats_api')->stats($server['hostname'], $server['port']);

            if (!is_array($actual[$name])) {
                header('HTTP/1.1 503 Service Unavailable');
                exit('Could not retrieve live stats from a configured server.');
            }

            # Calculating query time length
            $actual[$name]['query_time'] = max((microtime(true) - $time) * 1000, 1);
        }

        # Analysing stats
        foreach ($_ini->cluster($cluster) as $name => $server) {
            # Making an alias @FIXME Used ?
            $server = $name;

            # Diff between old and new dump
            # Missing or failed previous samples start a new baseline.
            $baseline = isset($previous[$server]) ? $previous[$server] : null;

            if ($baseline !== null && $baseline !== false) {
                if (!is_array($baseline)) {
                    header('HTTP/1.1 409 Conflict');
                    exit('Invalid live stats baseline. Reload the live stats page.');
                }

                # These fields are copied rather than subtracted by diff().
                $non_additive = array(
                    'libevent', 'pid', 'pointer_size', 'time', 'uptime', 'version', 'slab_reassign_last_busy_status',
                );

                if (is_array($actual[$server])) {
                    foreach ($actual[$server] as $key => $value) {
                        if (isset($baseline[$key])
                            && !in_array($key, $non_additive, true)
                        ) {
                            if (!is_numeric($value)
                                || !is_numeric($baseline[$key])
                                || !is_finite((float) $value)
                                || !is_finite((float) $baseline[$key])
                            ) {
                                header('HTTP/1.1 409 Conflict');
                                exit('Invalid live stats counters.');
                            }
                        }
                    }
                }
            }

            $stats[$server] = Library_Data_Analysis::diff(
                $baseline,
                $actual[$server]
            );
        }

        # Making stats for each server
        foreach ($stats as $server => $array) {
            # Analysing request
            if ((isset($stats[$server]['uptime'])) && ($stats[$server]['uptime'] > 0)) {
                # Computing stats
                $stats[$server] = Library_Data_Analysis::stats($stats[$server]);

                # Because we make a diff on every key, we must reasign some values
                $stats[$server]['bytes_percent'] = sprintf('%.1f', $actual[$server]['bytes'] / $actual[$server]['limit_maxbytes'] * 100);
                $stats[$server]['bytes'] = $actual[$server]['bytes'];
                $stats[$server]['limit_maxbytes'] = $actual[$server]['limit_maxbytes'];
                $stats[$server]['curr_connections'] = $actual[$server]['curr_connections'];
                $stats[$server]['query_time'] = $actual[$server]['query_time'];
            }
        }

        # Saving new stats dump
        liveStatsWrite($file_path, $actual);

        # Showing stats
        include 'View/LiveStats/Stats.phtml';
        break;

    # Default : No command
    default :
        # Initializing : making stats dump
        $stats = array();
        foreach ($_ini->cluster($cluster) as $name => $server) {
           $stats[$name] = Library_Command_Factory::instance('stats_api')
               ->stats($server['hostname'], $server['port']);

           if (!is_array($stats[$name])) {
              header('HTTP/1.1 503 Service Unavailable');
              exit('Could not retrieve live stats from a configured server.');
           }
        }


        # Saving first stats dump
        liveStatsWrite($file_path, $stats);

        # Searching for connection error, adding some time to refresh rate to prevent error
        $refresh_rate = max($_ini->get('refresh_rate'), count($_ini->cluster($cluster)) * 0.25 + (Library_Data_Error::count() * (0.5 + $_ini->get('connection_timeout'))));

        # Showing header
        include 'View/Header.phtml';

        # Showing live stats frame
        include 'View/LiveStats/Frame.phtml';

        # Showing footer
        include 'View/Footer.phtml';

        break;
}
