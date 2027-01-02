_: {
  den.infrastructure = {
    racks = {
      office.location = "office";
      garage.location = "garage";
    };
    locations = {
      kitchen = {
        label = "Kitchen";
        site = "home";
      };
      hallway = {
        label = "Hallway";
        site = "home";
      };
      office = {
        label = "Office closet";
        site = "home";
        ups = true;
      };
      garage = {
        label = "Garage";
        site = "home";
        ups = true;
      };
    };

    equipment = {
      frontier = {
        model = "frontier-ont";
        location = "office";
      };
      mikrotik = {
        model = "crs";
        location = "office";
        alternateFeed = "alternate-power";
      };
      omada = {
        model = "sg3218xp-m2-v2";
        location = "office";
      };
      # The permanent drops plug into the APs. Closet terminations are unrecorded.
      wifi = {
        model = "eap787";
        location = "kitchen";
        poe = "wireless";
      };
      wifi2 = {
        model = "eap787";
        location = "hallway";
        poe = "wireless2";
      };
      t730 = {
        model = "t730";
        location = "office";
      };
      hvn-hyp1 = {
        model = "server";
        location = "garage";
        host = "hvn-hyp1";
      };
      icx = {
        model = "icx7250";
        location = "garage";
      };
      netgear = {
        model = "netgear";
        location = "garage";
      };
      rescue = {
        model = "laptop";
        location = "garage";
      };
    };
  };
}
